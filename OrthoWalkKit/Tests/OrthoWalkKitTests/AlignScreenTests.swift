#if os(iOS)
import SwiftUI
import XCTest
@testable import OrthoWalkKit

/// Shows the line-up screen in a window. Set ORTHOWALK_SCREENS to a folder to keep the picture.
@MainActor
final class AlignScreenTests: XCTestCase {
    func testAlignScreenDrawsTheMapWhereItWasDragged() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "align-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try CaptureStore(dir)
        // Red to the east, green to the south.
        store.saveTile(TileKey(i: 0, j: 0), (0..<TileKey.bytes).map { i in
            [i / 4 % 512 > 255 ? 255 : 90, i / 4 / 512 > 255 ? 255 : 90, 90, 255][i % 4]
        })
        try store.close()
        let a = Alignment(frame: LocalFrame(44.9778, -93.265), yaw: 0, te: 0, tn: 0, fixes: 10, rmsMeters: 3)
        let pin = Pin(id: 1, type: PinType.presets[0], first: Pin.onMap(1.28, 0, 1.28)) // middle of the north-west quarter
        let model = AlignModel(SavedMap(dir: dir, alignment: a, tiles: dir), try XCTUnwrap(Preview(store, a)), PinFile([pin], a))
        model.strength = 1
        model.adjustment.turn = 90

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = UIHostingController(rootView: AlignView(model: model, cancel: {}, save: {}))
        window.makeKeyAndVisible()
        try await Task.sleep(for: .seconds(4)) // for imagery; the checks below don't need it
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { window.layer.render(in: $0.cgContext) }
        if let to = ProcessInfo.processInfo.environment["ORTHOWALK_SCREENS"] {
            try image.pngData()!.write(to: URL(fileURLWithPath: to).appending(path: "align.png"))
        }
        let c = RefinerTests.context(393, 852)
        c.draw(try XCTUnwrap(image.cgImage), in: CGRect(x: 0, y: 0, width: 393, height: 852))
        let data = c.data!.assumingMemoryBound(to: UInt8.self)
        // Turned a quarter clockwise, east (red) faces south and south (green) faces west.
        var counts = [String: (n: Int, x: Int, y: Int)]()
        for y in 0..<852 { for x in 0..<393 {
            let o = y * c.bytesPerRow + x * 4, p = (0..<3).map { Int(data[o + $0]) }
            func near(_ q: [Int]) -> Bool { zip(p, q).allSatisfy { abs($0 - $1) < 12 } }
            for (name, q) in [("red", [255, 90, 90]), ("green", [90, 255, 90])] where near(q) {
                let was = counts[name] ?? (0, 0, 0)
                counts[name] = (was.n + 1, was.x + x, was.y + y)
            }
        } }
        let red = try XCTUnwrap(counts["red"]), green = try XCTUnwrap(counts["green"])
        XCTAssertGreaterThan(red.n, 2000)
        XCTAssertGreaterThan(green.n, 2000)
        // Red alone was north-east, so it is now south-east. Green alone was south-west, now north-west.
        XCTAssertGreaterThan(red.x / red.n, green.x / green.n + 30)
        XCTAssertGreaterThan(red.y / red.n, green.y / green.n + 30)
    }
}
#endif
