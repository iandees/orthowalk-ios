import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd

/// Removes tracking drift once a capture is complete. ARKit's idea of where it is wanders by tens of
/// centimetres over a few minutes, so ground seen twice doesn't line up. This lays every photo flat,
/// matches the ones that overlap, and solves for a small move of each that makes them agree.
/// Call from a background thread.
final class Refiner {
    private struct Flat {
        var features = Features()
        /// World (x, z) of each feature.
        var points: [SIMD2<Double>] = []
        var cells = Set<SIMD2<Int32>>()
        var center: SIMD2<Double>
    }

    private let frames: [SavedFrame]
    private(set) var track = Track(times: [], moves: [])
    /// Pairs of photos matched that were taken a while apart.
    private(set) var matches = 0
    /// How many times a pin sighted twice was used to line photos up.
    private(set) var ties = 0

    private static let pxPerM = 100.0
    private static let reach = 2.6 // metres either side of the camera
    private static let maxRange = 3.2
    private static let cell = 20
    private static let features = 1800
    private static let near = 3
    private static let revisitNanos: Int64 = 8_000_000_000
    private static let maxRevisits = 12
    private static let maxShift = 1.5
    private static let minInliers = 12
    /// Two sides of a trunk or post are not quite the same point.
    private static let tieFloor: Float = 0.05

    init(_ frames: [SavedFrame]) { self.frames = frames }

    /// Matches and solves, also pulling together what `pins` say is the same spot.
    func solve(pins: [Pin] = [], progress: @escaping (Int) -> Void = { _ in }) throws {
        let count = frames.count
        let flats = Self.parallel(count, { progress(70 * $0 / count) }) { self.flatten(self.frames[$0]) }
        let pairs = self.pairs(flats)
        let found = Self.parallel(pairs.count, { progress(70 + 30 * $0 / pairs.count) }) { k in
            self.match(pairs[k].0, pairs[k].1, flats[pairs[k].0], flats[pairs[k].1])
        }.compactMap { $0 }
        matches = found.count { $0.j - $0.i > Self.near }
        let marked = pins.flatMap { $0.ties() }.compactMap { self.tie($0, $1) }
        ties = marked.count
        let steps = zip(frames, frames.dropFirst()).map { Double(simd_distance($0.shot.position, $1.shot.position)) }
        track = Track(
            times: frames.map(\.t),
            moves: try PoseGraph.solve(cx: flats.map(\.center.x), cz: flats.map(\.center.y), steps: steps, links: found + marked)
        )
    }

    private static func parallel<T>(_ count: Int, _ done: @escaping (Int) -> Void, _ work: @escaping (Int) -> T) -> [T] {
        var out = [T?](repeating: nil, count: count)
        var finished = 0
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: count) { i in
            let result = autoreleasepool { work(i) }
            lock.withLock {
                out[i] = result
                finished += 1
                done(finished)
            }
        }
        return out.map { $0! }
    }

    /// Redraws the mosaic from the photos at their corrected positions.
    func render(_ store: CaptureStore, queue: MTLCommandQueue, progress: (Int) -> Void = { _ in }) throws {
        let mosaic = try Mosaic(queue: queue)
        for (i, frame) in frames.enumerated() {
            try autoreleasepool {
                guard let texture = Self.texture(frame.file, queue.device) else { return }
                let shot = track.moves[i].apply(frame.shot)
                try mosaic.add(shot, SurfaceMesh(shot: shot, depth: frame.readDepth()), CameraImage(luma: texture), store)
                // Otherwise photos pile up in memory faster than the GPU can use them.
                if i % 4 == 3 { try mosaic.flush(store) }
            }
            progress(100 * (i + 1) / frames.count)
        }
        try mosaic.flush(store)
    }

    private static func texture(_ file: URL, _ device: MTLDevice) -> MTLTexture? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let c = CGContext(
                  data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: image.width, height: image.height, mipmapped: false)
        d.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: d), let data = c.data else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0, withBytes: data, bytesPerRow: c.bytesPerRow)
        return texture
    }

    /// The photo a sighting was made against: for a spot on the map, the one that had drawn it.
    func photoOf(_ s: Sighting) -> Int {
        if !s.onMap { return frames.indices.min { abs(frames[$0].t - s.t) < abs(frames[$1].t - s.t) } ?? 0 }
        // The live map showed the best view so far of each spot.
        func quality(_ i: Int) -> Float { frames[i].shot.quality(s.origin.x, s.origin.z) }
        return frames.indices.filter { s.t == 0 || frames[$0].t <= s.t }.max { quality($0) < quality($1) } ?? 0
    }

    private func tie(_ a: Sighting, _ b: Sighting) -> PoseGraph.Link? {
        let i = photoOf(a), j = photoOf(b)
        // Photos taken close together are already held to each other by tracking.
        if abs(frames[i].t - frames[j].t) < Self.revisitNanos { return nil }
        let sigma = sqrt(a.spread * a.spread + b.spread * b.spread + Self.tieFloor * Self.tieFloor)
        return PoseGraph.Link(
            i: i, j: j, a: [SIMD2(Double(a.target.x), Double(a.target.z))], b: [SIMD2(Double(b.target.x), Double(b.target.z))],
            sigma: Double(sigma)
        )
    }

    /// The photo in grey at about a quarter size, which is still finer than the 1 cm patch pixels.
    private static func grey(_ frame: SavedFrame) -> (pixels: [UInt8], width: Int, height: Int)? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(frame.shot.width, frame.shot.height)) / 4,
        ]
        guard let source = CGImageSourceCreateWithURL(frame.file as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        var pixels = [UInt8](repeating: 0, count: image.width * image.height)
        let drawn = pixels.withUnsafeMutableBytes { to in
            guard let c = CGContext(
                data: to.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return drawn ? (pixels, image.width, image.height) : nil
    }

    /// Resamples a photo as seen from straight above, 1 cm per pixel, and finds its features.
    private func flatten(_ frame: SavedFrame) -> Flat {
        let s = frame.shot
        let here = SIMD2(Double(s.position.x), Double(s.position.z))
        guard let grey = Self.grey(frame) else { return Flat(center: here) }
        let n = Int(2 * Self.reach * Self.pxPerM)
        let corner = ((here - Self.reach) * Self.pxPerM).rounded(.down)
        let x0 = Int(corner.x), z0 = Int(corner.y)
        let su = Float(grey.width) / s.width, sv = Float(grey.height) / s.height
        var patch = [Float](repeating: 0, count: n * n), valid = patch
        var cells = Set<SIMD2<Int32>>()
        var sum = SIMD2<Double>.zero, count = 0.0
        for row in 0..<n {
            let z = Float((Double(z0 + row) + 0.5) / Self.pxPerM)
            for col in 0..<n {
                let x = Float((Double(x0 + col) + 0.5) / Self.pxPerM)
                let d = SIMD3(x, s.ground.y(x, z), z) - s.position
                if simd_length_squared(d) > Float(Self.maxRange * Self.maxRange) { continue }
                let p = s.rotation * d
                if -p.z < 0.2 { continue }
                let u = (s.cx - s.fx * p.x / p.z) * su - 0.5, v = (s.cy + s.fy * p.y / p.z) * sv - 0.5
                if u < 1 || v < 1 || u > Float(grey.width - 3) || v > Float(grey.height - 3) { continue }
                let iu = Int(u), iv = Int(v), fu = u - Float(iu), fv = v - Float(iv)
                let o = iv * grey.width + iu
                let top = Float(grey.pixels[o]) * (1 - fu) + Float(grey.pixels[o + 1]) * fu
                let bottom = Float(grey.pixels[o + grey.width]) * (1 - fu) + Float(grey.pixels[o + grey.width + 1]) * fu
                patch[row * n + col] = top * (1 - fv) + bottom * fv
                valid[row * n + col] = 1
                sum += SIMD2(Double(x), Double(z)); count += 1
                if row % Self.cell == 0 && col % Self.cell == 0 {
                    // Same grid for every photo, so shared cells mean shared ground.
                    let c = SIMD2(Double(x0 + col), Double(z0 + row)) / Double(Self.cell)
                    cells.insert(SIMD2(Int32(c.x.rounded(.down)), Int32(c.y.rounded(.down))))
                }
            }
        }
        if count == 0 { return Flat(center: here) }
        let features = Features(patch: patch, valid: valid, n: n, limit: Self.features)
        let points = features.points.map { (SIMD2<Double>($0) + corner + 0.5) / Self.pxPerM }
        return Flat(features: features, points: points, cells: cells, center: sum / count)
    }

    /// Neighbours in time, plus revisits: pairs that overlap but were taken a while apart.
    private func pairs(_ flats: [Flat]) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var random = SplitMix64(1)
        for i in flats.indices {
            let a = flats[i]
            func overlaps(_ j: Int) -> Bool {
                let b = flats[j]
                if simd_distance(a.center, b.center) > 2 * Self.reach { return false }
                return Double(a.cells.intersection(b.cells).count) > 0.25 * Double(min(a.cells.count, b.cells.count))
            }
            let later = i + 1..<flats.count
            out += later.prefix(Self.near).filter(overlaps).map { (i, $0) }
            out += later.dropFirst(Self.near).filter { frames[$0].t - frames[i].t > Self.revisitNanos && overlaps($0) }
                .shuffled(using: &random).prefix(Self.maxRevisits).map { (i, $0) }
        }
        return out
    }

    private func match(_ i: Int, _ j: Int, _ a: Flat, _ b: Flat) -> PoseGraph.Link? {
        if a.points.count < 20 || b.points.count < 20 { return nil }
        let good = Features.match(a.features, b.features).filter { simd_distance(a.points[$0.0], b.points[$0.1]) < Self.maxShift }
        if good.count < Self.minInliers { return nil }
        let from = good.map { a.points[$0.0] - a.center }, to = good.map { b.points[$0.1] - a.center }
        let seed = UInt64(i * 31 + j)
        guard let (fit, keep) = Similarity.ransac(from, to, tolerance: 0.04, seed: seed),
              keep.count >= Self.minInliers, Double(keep.count) >= 0.2 * Double(good.count),
              abs(fit.scale - 1) <= 0.06, abs(degrees(fit.turn)) <= 12
        else { return nil }
        let xs = keep.map { from[$0].x }, zs = keep.map { from[$0].y }
        // Too bunched up to fix a rotation?
        if max(xs.max()! - xs.min()!, zs.max()! - zs.min()!) < 0.4 { return nil }
        var random = SplitMix64(seed)
        let use = keep.shuffled(using: &random).prefix(25)
        return PoseGraph.Link(i: i, j: j, a: use.map { a.points[good[$0].0] }, b: use.map { b.points[good[$0].1] })
    }
}
