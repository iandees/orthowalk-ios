import CoreGraphics
import CoreVideo
import ImageIO
import Metal
import XCTest
import simd
@testable import OrthoWalkKit

/// Runs the real shaders on this computer's GPU against synthetic camera images.
final class MosaicTests: XCTestCase {
    private let queue = MTLCreateSystemDefaultDevice()!.makeCommandQueue()!
    private var dir: URL!

    override func setUp() { dir = FileManager.default.temporaryDirectory.appending(path: "mosaic-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private typealias RGB = SIMD3<Float>
    private let red = RGB(255, 0, 0), green = RGB(0, 255, 0), blue = RGB(0, 0, 255)

    /// 1000x1000 image filled with `base`, with a 40 px red square at (700, 200).
    private func camera(_ base: RGB, ycbcr: Bool = false) -> CameraImage {
        func texture(_ format: MTLPixelFormat, _ size: Int, _ step: Int, _ bytes: (RGB) -> [UInt8]) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size, mipmapped: false)
            let t = queue.device.makeTexture(descriptor: d)!
            var data: [UInt8] = []
            for y in 0..<size { for x in 0..<size {
                let inside = (680..<720).contains(x * step) && (180..<220).contains(y * step)
                data += bytes(inside ? red : base)
            } }
            t.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0, withBytes: data, bytesPerRow: data.count / size)
            return t
        }
        func byte(_ v: Float) -> UInt8 { UInt8(min(max(v.rounded(), 0), 255)) }
        if !ycbcr { return CameraImage(luma: texture(.rgba8Unorm, 1000, 1) { [byte($0.x), byte($0.y), byte($0.z), 255] }) }
        func luma(_ c: RGB) -> Float { simd_dot(c, RGB(0.299, 0.587, 0.114)) }
        return CameraImage(
            luma: texture(.r8Unorm, 1000, 1) { [byte(luma($0))] },
            chroma: texture(.rg8Unorm, 500, 2) { [byte(128 + ($0.z - luma($0)) / 1.772), byte(128 + ($0.x - luma($0)) / 1.402)] }
        )
    }

    private func check(_ want: RGB?, _ tile: [UInt8], _ x: Float, _ z: Float, line: UInt = #line) {
        let o = (Int(z / 5.12 * 512) * 512 + Int(x / 5.12 * 512)) * 4
        guard let want else { return XCTAssertEqual(0, tile[o + 3], line: line) }
        for c in 0..<3 { XCTAssertEqual(want[c], Float(tile[o + c]), accuracy: 12, "got \(tile[o..<o + 4])", line: line) }
        XCTAssertGreaterThan(tile[o + 3], 0, line: line)
    }

    func testProjectsKeepsBestViewAndSurvivesReload() throws {
        for ycbcr in [false, true] {
            try? FileManager.default.removeItem(at: dir)
            let first = try CaptureStore(dir), mosaic = try Mosaic(queue: queue)
            let a = shotDown(x: 1), b = shotDown(x: 1.6)
            try mosaic.add(a, SurfaceMesh(shot: a, depth: nil), camera(blue, ycbcr: ycbcr), first)
            try mosaic.flush(first)
            // Image (700, 200) is 0.3 m right and 0.45 m towards -Z of the point below the camera.
            var tile = first.loadTile(TileKey(i: 0, j: 0))!
            check(red, tile, 1.305, 0.555)
            check(blue, tile, 1.005, 1.005)
            check(nil, tile, 3, 3)
            // 1.5 m square whose edges fall on cell centres, so allow one extra 10 cm cell each way.
            XCTAssertEqual(2.25, mosaic.coveredSquareMeters, accuracy: 0.32)
            try first.close()

            // A fresh mosaic must restore pixels and their quality from disk before adding a new view.
            let second = try CaptureStore(dir), reloaded = try Mosaic(queue: queue)
            try reloaded.add(b, SurfaceMesh(shot: b, depth: nil), camera(green, ycbcr: ycbcr), second)
            try reloaded.flush(second)
            tile = second.loadTile(TileKey(i: 0, j: 0))!
            check(blue, tile, 1.005, 1.005) // still best seen from the first position
            check(green, tile, 1.605, 1.005) // better from the second
            try second.close()
            XCTAssertEqual([TileKey(i: 0, j: 0)], second.tileKeys())
        }
    }

    func testRaisedObjectLandsAtItsTruePosition() throws {
        // The red square is the top of a box 0.5 m high: 1.0 m from the camera, so 0.2 m right and 0.3 m up.
        let mm = (0..<200 * 200).map { i -> UInt16 in
            let u = Float(i % 200) * 5 + 2.5, v = Float(i / 200) * 5 + 2.5
            return (660...740).contains(u) && (160...240).contains(v) ? 1000 : 1500
        }
        let depth = DepthMap(width: 200, height: 200, mm: mm, imageU: SIMD3(5, 0, 0), imageV: SIMD3(0, 5, 0))
        let store = try CaptureStore(dir), mosaic = try Mosaic(queue: queue), shot = shotDown()
        try mosaic.add(shot, SurfaceMesh(shot: shot, depth: depth), camera(blue), store)
        try mosaic.flush(store)
        let tile = store.loadTile(TileKey(i: 0, j: 0))!
        check(red, tile, 1.205, 0.705)
        check(nil, tile, 1.305, 0.555) // where flat projection would have smeared it
        try store.close()
    }

    func testScreenShadersCompile() throws {
        let library = try queue.device.makeLibrary(source: ScreenShaders.source, options: nil)
        for name in ["background", "line", "marker"] {
            _ = try queue.device.makeRenderPipelineState(descriptor: .screen(library, name + "Vertex", name + "Fragment"))
        }
    }

    func testFramesReadBackAsSaved() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_32BGRA, nil, &buffer)
        let move = Move(dx: 0.3, dz: -0.2, turn: 0.7, cx: 2.5, cz: 0)
        var shot = move.apply(shotDown())
        shot.width = 640; shot.height = 480
        shot.ground = Plane(a: 0.01, b: 0.02, c: 0.03)
        let depth = DepthMap(width: 4, height: 3, mm: (0..<12).map { UInt16($0 * 400) }, imageU: SIMD3(160, 0, 0), imageV: SIMD3(0, 160, 0))
        let store = try CaptureStore(dir)
        store.saveFrame(buffer!, shot, t: 123_456_789_012_345, depth: depth)
        store.saveFrame(buffer!, shot, t: 5, depth: nil)
        try store.close()
        let frames = try SavedFrame.readAll(dir)
        XCTAssertEqual([123_456_789_012_345, 5], frames.map(\.t))
        let got = frames[0].shot
        XCTAssertEqual(SIMD2(640, 480), SIMD2(got.width, got.height))
        XCTAssertEqual(shot.ground, got.ground)
        XCTAssertLessThan(simd_distance(shot.position, got.position), 1e-6)
        for (a, b) in [(shot.rotation.columns.0, got.rotation.columns.0), (shot.rotation.columns.2, got.rotation.columns.2)] {
            XCTAssertLessThan(simd_distance(a, b), 1e-5)
        }
        XCTAssertEqual(depth.mm, try frames[0].readDepth()!.mm)
        XCTAssertNil(try frames[1].readDepth())
    }
}

final class RefinerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "refiner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appending(path: "frames"), withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    static func context(_ w: Int, _ h: Int) -> CGContext {
        CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
    }

    /// Photographs a speckled floor from straight above, twice, with the second pass 30 cm adrift and
    /// turned 4 degrees, darker, and lower in contrast.
    func testLinesUpASecondPass() throws {
        var r = SplitMix64(5)
        let floor = Self.context(1400, 600) // 0.5 cm per pixel: 7 x 3 m
        floor.setFillColor(gray: 0.5, alpha: 1)
        floor.fill(CGRect(x: 0, y: 0, width: 1400, height: 600))
        for _ in 0..<6000 {
            floor.setFillColor(red: .random(in: 0...1, using: &r), green: .random(in: 0...1, using: &r), blue: .random(in: 0...1, using: &r), alpha: 1)
            let size = CGFloat.random(in: 3...15, using: &r)
            floor.fillEllipse(in: CGRect(x: .random(in: 0...1400, using: &r), y: .random(in: 0...600, using: &r), width: size, height: size))
        }
        let picture = floor.makeImage()!
        let turn = 4.0 * .pi / 180
        // Where tracking thinks the second pass's ground is, relative to where it really is.
        let drift = Move(dx: 0.3, dz: 0.1, turn: turn, cx: 3.5, cz: 1.5)
        var lines = Data()
        for i in 0..<20 {
            let second = i >= 10
            let x = 1.5 + Double(second ? 19 - i : i) * 0.4
            // 1.5 m up with f = 1500 px: 1 mm per pixel, so the photo spans 1.92 x 1.08 m.
            let photo = Self.context(1920, 1080)
            photo.translateBy(x: 960 - x * 1000, y: 540 - 1.5 * 1000)
            photo.interpolationQuality = .high
            photo.draw(picture, in: CGRect(x: 0, y: 0, width: 7000, height: 3000))
            if second {
                photo.setFillColor(gray: 0, alpha: 0.35)
                photo.fill(CGRect(x: 0, y: 0, width: 7000, height: 3000))
            }
            let file = CGImageDestinationCreateWithURL(dir.appending(path: "frames/\(i).jpg") as CFURL, "public.jpeg" as CFString, 1, nil)!
            CGImageDestinationAddImage(file, photo.makeImage()!, nil)
            XCTAssertTrue(CGImageDestinationFinalize(file))
            var shot = shotDown(x: Float(x), z: 1.5)
            if second { shot = drift.apply(shot) }
            let q = simd_quatf(shot.rotation.transpose).vector
            let record = FrameRecord(
                file: "frames/\(i).jpg", t_ns: Int64(i) * 2_000_000_000, position: [shot.position.x, shot.position.y, shot.position.z],
                quaternion_xyzw: [q.x, q.y, q.z, q.w], fx: 1500, fy: 1500, cx: 960, cy: 540, ground_abc: [0, 0, 0]
            )
            lines += try JSONEncoder().encode(record) + Data("\n".utf8)
        }
        try lines.write(to: dir.appending(path: "frames.jsonl"))

        let refiner = Refiner(try SavedFrame.readAll(dir))
        try refiner.solve()
        XCTAssertGreaterThanOrEqual(refiner.matches, 8)
        for i in 0..<9 {
            let x = 1.5 + Double(i) * 0.4, a = refiner.track.moves[i], b = refiner.track.moves[19 - i]
            let bx = drift.x(x, 1.5), bz = drift.z(x, 1.5)
            XCTAssertEqual(0, hypot(a.x(x, 1.5) - b.x(bx, bz), a.z(x, 1.5) - b.z(bx, bz)), accuracy: 0.02, "photo \(i)")
        }

        let store = try CaptureStore(dir.appending(path: "refined"))
        try refiner.render(store, queue: MTLCreateSystemDefaultDevice()!.makeCommandQueue()!)
        try store.close()
        // The floor's colours must land where they belong, in the first pass's coordinates.
        let tile = store.loadTile(TileKey(i: 0, j: 0))!
        let truth = floor.data!.assumingMemoryBound(to: UInt8.self)
        var close = 0, seen = 0
        for _ in 0..<400 {
            let px = Int.random(in: 100..<380, using: &r), pz = Int.random(in: 110..<190, using: &r) // mosaic cm
            let o = (pz * 512 + px) * 4
            if tile[o + 3] == 0 { continue }
            seen += 1
            // The bitmap's first row is the top, and so is the photo's, which faces -Z.
            let want = Int(truth[((pz * 2 + 1) * 1400 + px * 2 + 1) * 4 + 1])
            if abs(want - Int(tile[o + 1])) < 60 { close += 1 }
        }
        XCTAssertGreaterThan(seen, 350)
        XCTAssertGreaterThan(Double(close), 0.7 * Double(seen), "\(close) of \(seen)")
    }
}
