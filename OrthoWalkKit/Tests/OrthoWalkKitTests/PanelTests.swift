import ImageIO
import SwiftUI
import XCTest
@testable import OrthoWalkKit

/// Draws each panel with realistic content. Set ORTHOWALK_SCREENS to a folder to keep the pictures.
@MainActor
final class PanelTests: XCTestCase {
    private func render(_ name: String, height: CGFloat? = nil, _ view: some View) throws {
        let r = ImageRenderer(content: view.frame(width: 393, height: height).background(.white).environment(\.colorScheme, .light))
        r.scale = 2
        let image = try XCTUnwrap(r.cgImage)
        XCTAssertEqual(786, image.width)
        guard let dir = ProcessInfo.processInfo.environment["ORTHOWALK_SCREENS"] else { return }
        let url = URL(fileURLWithPath: dir).appending(path: "\(name).png")
        let file = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(file, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(file))
    }

    func testDecks() throws {
        try render("capture", CaptureDeck(
            progress: Readout(headline: "127 m²", detail: "219 photos, 3 pins"), gps: Readout(headline: "GPS ±4 m", detail: "Good"),
            recording: true, started: true, canLineUp: false, pinType: PinType.presets[1]
        ))
        try render("ready", CaptureDeck(
            progress: Readout(headline: "Ready", detail: "Tap the pink button to start"),
            gps: Readout(headline: "GPS ±56 m", detail: "Too rough to use"), recording: false, started: false, canLineUp: true, pinType: PinType.presets[0]
        ))
        try render("pin-new", PinDeck(pin: SelectedPin(name: "Tree 1", icon: .tree, sigma: 14, canUndo: false, bearings: [3.3])))
        try render("pin-good", PinDeck(pin: SelectedPin(name: "Building corner 12", icon: .corner, sigma: 0.24, canUndo: true, bearings: [3.3, 4.2, 2.1])))
        try render("picker", TypePicker { _ in })
        try render("icons", HStack { ForEach(Icon.allCases, id: \.self) { IconView(icon: $0) } })
    }

    func testPreviewIsNorthUpAndResultFits() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "preview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try CaptureStore(dir)
        // Red to the east, green to the south.
        store.saveTile(TileKey(i: 0, j: 0), (0..<TileKey.bytes).map { i in
            [i / 4 % 512 > 255 ? 255 : 90, i / 4 / 512 > 255 ? 255 : 90, 90, 255][i % 4]
        })
        try store.close()
        let a = Alignment(frame: LocalFrame(45, -93), yaw: 0, te: 0, tn: 0, fixes: 10, rmsMeters: 3.6)
        let image = try XCTUnwrap(Preview(store, a)).image
        let c = RefinerTests.context(image.width, image.height)
        c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = c.data!.assumingMemoryBound(to: UInt8.self)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { (0..<3).map { data[y * c.bytesPerRow + x * 4 + $0] } }
        XCTAssertEqual([255, 90, 90], pixel(image.width - 50, 50))
        XCTAssertEqual([90, 255, 90], pixel(50, image.height - 50))

        try render("result", height: 780, ResultView(stage: .finished(.init(
            heading: "Saved to Files", text: "Includes 3 pins. GPS fixes were typically 3.6 m from the fitted track. Line it up with imagery before tracing.",
            preview: image, files: [dir], canLineUp: true
        ))))
        try render("exporting", height: 780, ResultView(stage: .working("Lining up the photos", percent: 45)))
    }
}
