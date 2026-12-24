import Metal
import XCTest
@testable import OrthoWalkKit

/// Redoes a capture copied from a phone, Android or iOS, without changing it:
/// ORTHOWALK_CAPTURE=<capture folder> ORTHOWALK_OUT=<new folder> swift test --filter RedoTests
final class RedoTests: XCTestCase {
    func testRedoCapture() throws {
        let env = ProcessInfo.processInfo.environment
        guard let from = env["ORTHOWALK_CAPTURE"], let to = env["ORTHOWALK_OUT"] else { throw XCTSkip("No capture given") }
        let dir = URL(fileURLWithPath: from), out = URL(fileURLWithPath: to)
        let frames = try SavedFrame.readAll(dir)
        let refiner = Refiner(frames), clock = ContinuousClock(), store = try CaptureStore(out)
        let solving = try clock.measure { try refiner.solve() }
        let drawing = try clock.measure { try refiner.render(store, queue: MTLCreateSystemDefaultDevice()!.makeCommandQueue()!) }
        try store.close()
        print("REDO \(frames.count) photos, \(refiner.matches) revisits matched, solved in \(solving), drawn in \(drawing)")
        let moves = refiner.track.moves.map { [$0.dx, $0.dz, $0.turn, $0.cx, $0.cz] }
        try JSONEncoder().encode(moves).write(to: out.appending(path: "moves.json"))

        guard let gps = try? String(contentsOf: dir.appending(path: "gps.jsonl"), encoding: .utf8) else { return }
        var aligner = GeoAligner()
        for line in gps.split(separator: "\n") {
            let r = try JSONDecoder().decode(GpsRecord.self, from: Data(line.utf8))
            aligner.addFix(.init(x: r.ar_x, z: r.ar_z, lat: r.lat, lon: r.lon, accuracy: r.accuracy, t: r.t_ns))
            if let yaw = r.compass_yaw { aligner.addCompassYaw(yaw) }
        }
        guard let a = aligner.corrected(refiner.track).solve() else { return print("REDO no usable GPS") }
        try GeoTiffExporter.export(store.tileKeys(), load: store.loadTile, align: a, to: out.appending(path: "redo.tif"))
    }
}
