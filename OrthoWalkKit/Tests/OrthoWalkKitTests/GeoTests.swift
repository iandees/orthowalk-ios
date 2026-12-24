import XCTest
import simd
@testable import OrthoWalkKit

final class GeoTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "geo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    private func walk(_ yaw: Double, _ length: Double, bias: Double = 0) -> GeoAligner {
        let f = LocalFrame(45, -93)
        var g = GeoAligner()
        for i in 0...60 {
            let x = length * Double(i) / 60, z = -0.3 * x
            let e = cos(yaw) * x + sin(yaw) * z + 10, n = sin(yaw) * x - cos(yaw) * z - 20 + bias * Double(i) / 60
            g.addFix(.init(x: x, z: z, lat: f.lat(n), lon: f.lon(e), accuracy: 4))
        }
        return g
    }

    func testRecoversLongWalkFromGpsAlone() {
        let a = walk(2, 100).solve()!
        XCTAssertEqual(2, a.yaw, accuracy: 1e-3)
        XCTAssertLessThan(a.rmsMeters, 0.01)
        let e = a.frame.east(a.lon(12, 7)), n = a.frame.north(a.lat(12, 7))
        XCTAssertEqual(12, a.arX(e, n), accuracy: 1e-6)
        XCTAssertEqual(7, a.arZ(e, n), accuracy: 1e-6)
    }

    func testCompassDominatesShortWalkButNotLongOne() {
        var short = walk(1, 5, bias: 4)
        short.addCompassYaw(1)
        XCTAssertEqual(1, short.solve()!.yaw, accuracy: 0.1)
        var long = walk(1, 200)
        long.addCompassYaw(1.2)
        XCTAssertEqual(1, long.solve()!.yaw, accuracy: 0.01)
    }

    func testCompassYawAgreesWithTheAlignment() {
        // Whatever the yaw, heading along a direction in the AR world must lead that way on the map.
        for yaw in [-2.5, -0.3, 0, 1.1, 3] {
            let a = Alignment(frame: LocalFrame(45, -93), yaw: yaw, te: 0, tn: 0, fixes: 1, rmsMeters: 0)
            for angle in stride(from: 0.0, to: 6.2, by: 0.7) {
                let x = cos(angle), z = sin(angle)
                let heading = degrees(atan2(a.frame.east(a.lon(x, z)), a.frame.north(a.lat(x, z))))
                let got = GeoAligner.yaw(heading: heading, top: SIMD3(Float(x) * 0.8, 0.6, Float(z) * 0.8))!
                XCTAssertEqual(0, GeoAligner.wrap(got - yaw), accuracy: 1e-5)
            }
        }
        XCTAssertNil(GeoAligner.yaw(heading: 0, top: SIMD3(0.1, 0.99, 0)))
    }

    func testAFewOverconfidentFixesDoNotDragTheMap() {
        let truth = Alignment(frame: LocalFrame(45, -93), yaw: 0.4, te: 0, tn: 0, fixes: 1, rmsMeters: 0)
        var g = GeoAligner()
        for i in 0..<600 {
            let x = 20 * sin(Double(i) / 50), z = 20 * sin(Double(i) / 70)
            let bad = i % 60 == 0 // 10 fixes, 4 m off, claiming half a metre
            let e = truth.frame.east(truth.lon(x, z)) + (bad ? 4 : 0)
            g.addFix(.init(x: x, z: z, lat: truth.lat(x, z), lon: truth.frame.lon(e), accuracy: bad ? 0.5 : 5, t: Int64(i) * 1000))
        }
        let a = g.solve()!
        XCTAssertEqual(truth.frame.east(truth.lon(0, 0)), truth.frame.east(a.lon(0, 0)), accuracy: 0.25)
    }

    func testTurningTheTrackTurnsTheAlignmentToMatch() {
        let move = Move(dx: 1, dz: 2, turn: 0.2, cx: 3, cz: 4)
        let truth = Alignment(frame: LocalFrame(45, -93), yaw: 0.4, te: 5, tn: 6, fixes: 1, rmsMeters: 0)
        var g = GeoAligner()
        for i in 0...20 {
            let x = Double(i) * 2, z = i > 10 ? 15.0 : 0
            // Fixes are where the corrected walk really is: 0.4 rad from the true AR axes.
            let rx = move.x(x, z), rz = move.z(x, z)
            g.addFix(.init(x: x, z: z, lat: truth.lat(rx, rz), lon: truth.lon(rx, rz), accuracy: 1, t: Int64(i) * 1000))
        }
        XCTAssertEqual(0.2, g.solve()!.yaw, accuracy: 1e-6)
        g.addCompassYaw(0.2)
        let fixed = g.corrected(Track(times: [0, 20000], moves: [move, move])).solve()!
        XCTAssertEqual(0.4, fixed.yaw, accuracy: 1e-6)
        XCTAssertEqual(truth.lon(7, 9), fixed.lon(7, 9), accuracy: 1e-7)
        XCTAssertEqual(truth.lat(7, 9), fixed.lat(7, 9), accuracy: 1e-7)
    }

    // MARK: Lining up by hand

    private let base = Alignment(frame: LocalFrame(45, -93), yaw: 0.3, te: 2, tn: -5, fixes: 100, rmsMeters: 2)
    private let moved = Adjustment(dx: 8, dy: 14, turn: 7, scale: 1.05)
    private let cx = Mercator.x(-93) + 10, cy = Mercator.y(45) - 6

    func testAdjustedAlignmentPutsPointsWhereTheyWereDragged() {
        let a = moved.apply(base, cx, cy)
        for (x, z) in [(0.0, 0.0), (25, 0), (-10, 18)] {
            let p = moved.move(Mercator.x(base.lon(x, z)), Mercator.y(base.lat(x, z)), cx, cy)
            // Within a few centimetres: mercator stretches north and east very slightly differently.
            XCTAssertEqual(p.x, Mercator.x(a.lon(x, z)), accuracy: 0.15)
            XCTAssertEqual(p.y, Mercator.y(a.lat(x, z)), accuracy: 0.15)
        }
        let e = a.frame.east(a.lon(12, -7)), n = a.frame.north(a.lat(12, -7))
        XCTAssertEqual(12, a.arX(e, n), accuracy: 1e-6)
        XCTAssertEqual(-7, a.arZ(e, n), accuracy: 1e-6)
    }

    func testTurnIsClockwise() {
        let p = Adjustment(turn: 90).move(0, 10, 0, 0)
        XCTAssertEqual(10, p.x, accuracy: 1e-9)
        XCTAssertEqual(0, p.y, accuracy: 1e-9)
    }

    func testSavedMapAndPinsReadBack() throws {
        let capture = dir.appending(path: "20260101-000000")
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        let map = SavedMap(dir: capture, alignment: base, tiles: capture.appending(path: "refined"))
        try map.write(compass: true)
        try PinFile([Pin(id: 4, type: PinType.presets[0], first: Pin.onMap(7, 0, 9))], base).write(to: map.pinsFile)
        let read = try SavedMap(reading: SavedMap.latest(in: dir)!)
        XCTAssertEqual(base.yaw, read.alignment.yaw)
        XCTAssertEqual("refined", read.tiles.lastPathComponent)
        XCTAssertEqual(Adjustment(), read.adjustment())
        try read.save(moved)
        XCTAssertEqual(moved, read.adjustment())

        let pin = try read.pins()!.features[0]
        XCTAssertEqual(base.lon(7, 9), pin.geometry.coordinates[0], accuracy: 1e-9)
        XCTAssertEqual(base.lat(7, 9), pin.geometry.coordinates[1], accuracy: 1e-9)
        XCTAssertEqual(.text("tree"), pin.properties["natural"])
        XCTAssertEqual(.number(1), pin.properties["orthowalk:sightings"])
        let shifted = try Adjustment(dx: 10).apply(read.pins()!, cx, cy).features[0].geometry.coordinates
        XCTAssertEqual(Mercator.x(base.lon(7, 9)) + 10, Mercator.x(shifted[0]), accuracy: 1e-6)
    }

    /// Set ORTHOWALK_TIFF to keep the file for checking with GDAL.
    func testExportWritesATiff() throws {
        // Red tiles with a green 20 cm square centred at AR (1.0, 2.0).
        var data = [UInt8](repeating: 0, count: TileKey.bytes)
        for i in 0..<512 * 512 { data[4 * i] = 255; data[4 * i + 3] = 255 }
        for y in 190..<210 { for x in 90..<110 { data[(y * 512 + x) * 4] = 0; data[(y * 512 + x) * 4 + 1] = 255 } }
        let a = walk(0.5, 100).solve()!
        let kept = ProcessInfo.processInfo.environment["ORTHOWALK_TIFF"].map { URL(fileURLWithPath: $0) }
        let file = kept ?? dir.appending(path: "test.tif")
        let keys: Set = [TileKey(i: 0, j: 0), TileKey(i: -1, j: 0), TileKey(i: 8, j: 3)]
        try GeoTiffExporter.export(keys, load: { _ in data }, align: a, to: file)
        XCTAssertGreaterThan(try Data(contentsOf: file).count, 1000)
        print("TIFF green at \(a.lon(1, 2)) \(a.lat(1, 2))")
    }
}
