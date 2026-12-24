import Accelerate
import Foundation
import simd

/// Finds and matches distinctive points in ground patches that all share one scale and one compass
/// orientation. That is what lets this be much simpler than SIFT: descriptors stay upright, and only
/// the few degrees that tracking drifts have to be tolerated.
struct Features {
    /// Pixel positions in the patch, with whole numbers at pixel centres.
    var points: [SIMD2<Float>] = []
    /// 128 numbers per point, scaled so that each point's have a length of about 512.
    var descriptors: [UInt8] = []

    static let size = 128
    /// Blur levels searched, in pixels: from 0.6 to 4, three per doubling. Starting this fine finds as
    /// many matches on real paving as OpenCV's SIFT does; starting at 1 finds a third as many.
    private static let sigmas: [Float] = (-2..<7).map { pow(2, Float($0) / 3) }

    init() {}

    /// `patch` is n x n grey levels (0-255) and `valid` is 1 where the patch has data, else 0.
    init(patch: [Float], valid: [Float], n: Int, limit: Int) {
        // Even out brightness and contrast, so shade and exposure don't matter.
        let weight = Self.blur(valid, n, 10)
        let mean = Self.blur(zip(patch, valid).map { $0 * $1 }, n, 10)
        let square = Self.blur(zip(patch, valid).map { $0 * $0 * $1 }, n, 10)
        var even = [Float](repeating: 0, count: n * n)
        for i in even.indices where valid[i] > 0 && weight[i] > 0.01 {
            let m = mean[i] / weight[i]
            even[i] = (patch[i] - m) / sqrt(max(square[i] / weight[i] - m * m, 0) + 4)
        }
        let inside = Self.blur(valid, n, 3)
        let levels = Self.sigmas.map { Self.blur(even, n, $0) }
        let bands = (1..<levels.count).map { l in vDSP.subtract(levels[l], levels[l - 1]) }

        var found: [(strength: Float, x: Int, y: Int, level: Int)] = []
        for l in 1..<bands.count - 1 {
            for y in 8..<n - 8 {
                for x in 8..<n - 8 {
                    let i = y * n + x
                    let v = bands[l][i]
                    if abs(v) < 0.015 || inside[i] < 0.97 { continue }
                    if Self.isPeak(bands, l, i, n, v) && !Self.isEdge(bands[l], i, n) { found.append((abs(v), x, y, l)) }
                }
            }
        }
        found.sort { $0.strength > $1.strength }
        for f in found.prefix(limit) {
            let b = bands[f.level], i = f.y * n + f.x
            func offset(_ before: Float, _ after: Float) -> Float {
                let curve = before + after - 2 * b[i]
                return abs(curve) < 1e-6 ? 0 : min(max((before - after) / (2 * curve), -0.5), 0.5)
            }
            let p = SIMD2(Float(f.x) + offset(b[i - 1], b[i + 1]), Float(f.y) + offset(b[i - n], b[i + n]))
            points.append(p)
            descriptors += Self.describe(levels[f.level], n, p, Self.sigmas[f.level])
        }
    }

    private static func isPeak(_ bands: [[Float]], _ l: Int, _ i: Int, _ n: Int, _ v: Float) -> Bool {
        for level in [l, l - 1, l + 1] {
            for row in [i - n, i, i + n] {
                for j in row - 1...row + 1 where !(level == l && j == i) {
                    if v > 0 ? bands[level][j] >= v : bands[level][j] <= v { return false }
                }
            }
        }
        return true
    }

    /// Points along a straight edge can slide, so they are no use.
    private static func isEdge(_ b: [Float], _ i: Int, _ n: Int) -> Bool {
        let xx = b[i - 1] + b[i + 1] - 2 * b[i], yy = b[i - n] + b[i + n] - 2 * b[i]
        let xy = (b[i + n + 1] - b[i + n - 1] - b[i - n + 1] + b[i - n - 1]) / 4
        let det = xx * yy - xy * xy
        return det <= 0 || (xx + yy) * (xx + yy) * 10 >= 121 * det
    }

    /// Histograms of gradient direction over a 4 x 4 grid of cells around the point.
    private static func describe(_ image: [Float], _ n: Int, _ p: SIMD2<Float>, _ sigma: Float) -> [UInt8] {
        let cell = 3 * max(sigma, 1.6)
        var h = [Float](repeating: 0, count: size)
        for row in 0..<16 {
            for col in 0..<16 {
                // Position in cells from the centre, sampling four times per cell.
                let gx = (Float(col) - 7.5) / 4, gy = (Float(row) - 7.5) / 4
                let x = Int((p.x + gx * cell).rounded()), y = Int((p.y + gy * cell).rounded())
                if x < 1 || y < 1 || x >= n - 1 || y >= n - 1 { continue }
                let i = y * n + x
                let dx = image[i + 1] - image[i - 1], dy = image[i + n] - image[i - n]
                let strength = sqrt(dx * dx + dy * dy) * exp(-(gx * gx + gy * gy) / 8)
                if strength == 0 { continue }
                let bin = (atan2(dy, dx) / (2 * .pi) + 1) * 8
                let cx = gx + 1.5, cy = gy + 1.5
                let x0 = cx.rounded(.down), y0 = cy.rounded(.down), b0 = bin.rounded(.down)
                for corner in 0..<8 {
                    let ix = Int(x0) + (corner & 1), iy = Int(y0) + (corner >> 1 & 1)
                    if ix < 0 || iy < 0 || ix > 3 || iy > 3 { continue }
                    let wx = corner & 1 == 1 ? cx - x0 : 1 - cx + x0
                    let wy = corner >> 1 & 1 == 1 ? cy - y0 : 1 - cy + y0
                    let wb = corner >> 2 == 1 ? bin - b0 : 1 - bin + b0
                    h[(iy * 4 + ix) * 8 + (Int(b0) + corner >> 2 & 1) % 8] += strength * wx * wy * wb
                }
            }
        }
        func normalise() {
            let length = sqrt(vDSP.sumOfSquares(h))
            if length > 0 { vDSP.divide(h, length, result: &h) }
        }
        normalise()
        for i in h.indices { h[i] = min(h[i], 0.2) } // so one strong edge doesn't dominate
        normalise()
        return h.map { UInt8(min($0 * 512, 255)) }
    }

    static func blur(_ image: [Float], _ n: Int, _ sigma: Float) -> [Float] {
        let reach = Int((3 * sigma).rounded(.up))
        var kernel = (-reach...reach).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        vDSP.divide(kernel, vDSP.sum(kernel), result: &kernel)
        var source = image
        var out = [Float](repeating: 0, count: n * n)
        source.withUnsafeMutableBytes { from in
            out.withUnsafeMutableBytes { to in
                var a = vImage_Buffer(data: from.baseAddress, height: UInt(n), width: UInt(n), rowBytes: n * 4)
                var b = vImage_Buffer(data: to.baseAddress, height: UInt(n), width: UInt(n), rowBytes: n * 4)
                vImageSepConvolve_PlanarF(
                    &a, &b, nil, 0, 0, kernel, UInt32(kernel.count), kernel, UInt32(kernel.count), 0, 0, vImage_Flags(kvImageEdgeExtend)
                )
            }
        }
        return out
    }

    /// Index pairs whose descriptors are clearly closer to each other than to anything else.
    static func match(_ a: Features, _ b: Features) -> [(Int, Int)] {
        let rows = a.points.count, cols = b.points.count
        if rows == 0 || cols < 2 { return [] }
        let left = vDSP.multiply(1 / 512, vDSP.integerToFloatingPoint(a.descriptors, floatingPointType: Float.self))
        let right = vDSP.multiply(1 / 512, vDSP.integerToFloatingPoint(b.descriptors, floatingPointType: Float.self))
        var turned = [Float](repeating: 0, count: right.count)
        vDSP_mtrans(right, 1, &turned, 1, UInt(size), UInt(cols))
        var alike = [Float](repeating: 0, count: rows * cols)
        vDSP_mmul(left, 1, turned, 1, &alike, 1, UInt(rows), UInt(cols), UInt(size))
        var out: [(Int, Int)] = []
        for i in 0..<rows {
            var best: Float = -1, second: Float = -1, at = 0
            for j in 0..<cols {
                let v = alike[i * cols + j]
                if v > best { second = best; best = v; at = j } else if v > second { second = v }
            }
            // For unit vectors, squared distance is 2 - 2 * similarity.
            if max(1 - best, 0) < 0.8 * 0.8 * max(1 - second, 0) { out.append((i, at)) }
        }
        return out
    }
}

/// A turn, resize and shift: b = m * a + t, treating points as complex numbers.
struct Similarity {
    var m: SIMD2<Double>, t: SIMD2<Double>

    var scale: Double { simd_length(m) }
    var turn: Double { atan2(m.y, m.x) }

    func apply(_ p: SIMD2<Double>) -> SIMD2<Double> { SIMD2(m.x * p.x - m.y * p.y, m.y * p.x + m.x * p.y) + t }

    /// Least-squares fit, or nil if the points coincide.
    init?(_ a: [SIMD2<Double>], _ b: [SIMD2<Double>]) {
        let ca = a.reduce(.zero, +) / Double(a.count), cb = b.reduce(.zero, +) / Double(b.count)
        var re = 0.0, im = 0.0, square = 0.0
        for (p, q) in zip(a, b) {
            let u = p - ca, v = q - cb
            re += u.x * v.x + u.y * v.y; im += u.x * v.y - u.y * v.x; square += simd_length_squared(u)
        }
        if square < 1e-12 { return nil }
        m = SIMD2(re, im) / square
        t = .zero
        t = cb - apply(ca)
    }

    /// The fit that most points agree with to within `tolerance`, and which points those are.
    static func ransac(_ a: [SIMD2<Double>], _ b: [SIMD2<Double>], tolerance: Double, seed: UInt64) -> (fit: Similarity, inliers: [Int])? {
        if a.count < 2 { return nil }
        var random = SplitMix64(seed)
        func inliers(_ s: Similarity) -> [Int] {
            a.indices.filter { simd_distance_squared(s.apply(a[$0]), b[$0]) < tolerance * tolerance }
        }
        var best: (fit: Similarity, inliers: [Int])?
        var tries = 3000, done = 0
        while done < tries {
            done += 1
            let i = Int.random(in: a.indices, using: &random), j = Int.random(in: a.indices, using: &random)
            guard i != j, let s = Similarity([a[i], a[j]], [b[i], b[j]]) else { continue }
            let agree = inliers(s)
            if agree.count <= max(best?.inliers.count ?? 0, 2) { continue }
            best = (s, agree)
            // Enough tries to be 99% sure of having drawn a good pair.
            let share = Double(agree.count) / Double(a.count)
            tries = min(tries, share > 0.999 ? 0 : Int(log(0.01) / log(1 - share * share)) + 1)
        }
        for _ in 0..<5 {
            guard let now = best, let s = Similarity(now.inliers.map { a[$0] }, now.inliers.map { b[$0] }) else { break }
            let agree = inliers(s)
            if agree.count < now.inliers.count { break }
            best = (s, agree)
            if agree == now.inliers { break }
        }
        return best
    }
}
