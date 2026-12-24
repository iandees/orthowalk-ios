import XCTest
import simd
@testable import OrthoWalkKit

final class PinTests: XCTestCase {
    private let tree = PinType.presets[0]

    /// Looks from (x, 1.5, z) at a target point, believing it to be `range` metres away.
    private func look(_ x: Float, _ z: Float, _ target: SIMD3<Float>, _ range: Float, _ sigma: Float) -> Sighting {
        let from = SIMD3(x, 1.5, z)
        return Sighting(origin: from, direction: simd_normalize(target - from), range: range, rangeSigma: sigma)
    }

    func testTwoAnglesLocateADistantTreeWithoutDepth() {
        // Tree at (3, -15), aimed at different heights on the trunk; range is a useless 5 m guess.
        var pin = Pin(id: 1, type: tree, first: look(0, 0, SIMD3(3, 2, -15), 5, 20))
        XCTAssertGreaterThan(pin.fix.sigma, 3)
        XCTAssertFalse(pin.add(look(8, 0, SIMD3(3, 0.5, -15), 5, 20))) // a guessed range is not a move
        XCTAssertEqual(3, pin.fix.x, accuracy: 0.25)
        XCTAssertEqual(-15, pin.fix.z, accuracy: 0.5)
        XCTAssertLessThan(pin.fix.sigma, 0.8)
        pin.undo()
        XCTAssertGreaterThan(pin.fix.sigma, 3)
    }

    func testDisagreeingSightingsReportMoreError() {
        let a = look(0, 0, SIMD3(0, 1, -4), 4, 0.3), b = look(4, -4, SIMD3(0, 1, -4), 4, 0.3)
        let wrong = look(4, -4, SIMD3(0, 1, -5.5), 4, 0.3)
        XCTAssertGreaterThan(Pin.solve([a, wrong]).sigma, 2 * Pin.solve([a, b]).sigma)
    }

    func testMapPlacementOverridesEarlierSightings() {
        var pin = Pin(id: 1, type: tree, first: look(0, 0, SIMD3(0, 0, -2), 2.5, 0.05))
        pin.add(Pin.onMap(7, 0, 9))
        XCTAssertEqual(0, hypot(pin.fix.x - 7, pin.fix.z - 9), accuracy: 1e-3)
        XCTAssertEqual(1, pin.views)
    }

    func testDraggingToAnotherTreeMovesThePinInsteadOfAveraging() {
        // From a real walk: placed on one tree, dragged onto its neighbour 2.3 m away, then dragged back.
        var pin = Pin(id: 5, type: tree, first: Pin.onMap(0.166, -0.5, -5.824))
        func sighting(_ x: Float, _ z: Float, _ d: SIMD3<Float>, _ range: Float, _ sigma: Float) -> Sighting {
            Sighting(origin: SIMD3(x, -0.1, z), direction: d, range: range, rangeSigma: sigma)
        }
        XCTAssertTrue(pin.add(sighting(-1.482, -5.622, SIMD3(0.018, -0.607, -0.794), 2.353, 0.085)))
        XCTAssertEqual(-1.44, pin.fix.x, accuracy: 0.05); XCTAssertEqual(-7.49, pin.fix.z, accuracy: 0.05)
        XCTAssertTrue(pin.add(sighting(-1.152, -5.436, SIMD3(0.661, -0.703, -0.261), 2.033, 0.071)))
        XCTAssertEqual(0.19, pin.fix.x, accuracy: 0.05); XCTAssertEqual(-5.97, pin.fix.z, accuracy: 0.05)
        XCTAssertLessThan(pin.fix.sigma, 0.1)
        pin.undo()
        XCTAssertEqual(-7.49, pin.fix.z, accuracy: 0.05)
        // A second look at the same tree still refines.
        XCTAssertFalse(pin.add(sighting(-1.771, -8.712, SIMD3(0.203, -0.745, 0.636), 1.815, 0.063)))
        XCTAssertEqual(2, pin.views)
    }

    private func seen(_ x: Float, _ seconds: Int64) -> Sighting {
        Sighting(origin: SIMD3(x, 1.5, 0), direction: SIMD3(0, -1, 0), range: 1.5, rangeSigma: 0.05, t: seconds * 1_000_000_000)
    }

    func testALaterMoveTiesBothSpotsTogether() {
        var pin = Pin(id: 1, type: tree, first: seen(0, 10))
        XCTAssertTrue(pin.add(seen(0.6, 200)))
        XCTAssertEqual(0.6, pin.fix.x, accuracy: 0.01)
        XCTAssertEqual([0], pin.ties().map { $0.0.target.x })
        XCTAssertEqual([0.6], pin.ties().map { $0.1.target.x })
    }

    func testFixingBadAimAtOnceTiesNothingToTheMistake() {
        var pin = Pin(id: 1, type: tree, first: seen(0, 10))
        XCTAssertTrue(pin.add(seen(0.6, 14)))
        XCTAssertTrue(pin.ties().isEmpty)
        pin.add(seen(0.62, 300))
        XCTAssertEqual([0.6], pin.ties().map { $0.0.target.x })
    }

    func testSomethingElseEntirelyIsNotTied() {
        var pin = Pin(id: 1, type: tree, first: Pin.onMap(0, 0, 0, t: 10_000_000_000))
        pin.add(seen(2.3, 200))
        XCTAssertTrue(pin.ties().isEmpty)
    }

    func testOnceDriftIsRemovedBothSpotsCountAgain() {
        var pin = Pin(id: 1, type: tree, first: seen(0, 10))
        pin.add(seen(0.6, 200))
        let corrected = pin.map { s in
            var s = s
            if s.t > 100_000_000_000 { s.origin.x -= 0.58 }
            return s
        }
        XCTAssertEqual(2, corrected.views)
        XCTAssertEqual(0.01, corrected.fix.x, accuracy: 0.01)
    }

    func testLookUsesDepthThenGroundThenGuess() {
        let shot = shotDown()
        func fix(_ mm: UInt16?) -> PinFix {
            let depth = mm.map {
                DepthMap(width: 100, height: 100, mm: Array(repeating: $0, count: 10000), imageU: SIMD3(10, 0, 0), imageV: SIMD3(0, 10, 0))
            }
            return Pin(id: 1, type: tree, first: Pin.look(shot, 700, 200, depth: depth, hasGround: true)).fix
        }
        XCTAssertEqual(1.2, fix(1000).x, accuracy: 0.01); XCTAssertEqual(0.7, fix(1000).z, accuracy: 0.01)
        XCTAssertEqual(1.3, fix(1540).x, accuracy: 0.01); XCTAssertEqual(0.55, fix(1540).z, accuracy: 0.01)
        XCTAssertEqual(1.3, fix(nil).x, accuracy: 0.01)
        XCTAssertGreaterThan(Pin.look(shot, 700, 200, depth: nil, hasGround: false).rangeSigma, 10)
    }
}
