import XCTest
import simd
@testable import OrthoWalkKit

final class PoseGraphTests: XCTestCase {
    /// Walks 40 m out and back over 200 photos while tracking slowly drifts, with some wrong matches.
    func testUndoesDriftOnAnOutAndBackWalk() throws {
        let n = 200
        var r = SplitMix64(3)
        let trueX = (0..<n).map { Double($0 < 100 ? $0 : 199 - $0) * 0.4 }
        func drift(_ i: Int) -> Move { Move(dx: 0.004 * Double(i), dz: 0.3 * sin(Double(i) / 60), turn: 0.0002 * Double(i), cx: trueX[i], cz: 0) }
        var links: [PoseGraph.Link] = []
        func link(_ i: Int, _ j: Int, wrong: Double = 0) {
            var l = PoseGraph.Link(i: i, j: j, a: [], b: [])
            let p = drift(i), q = drift(j)
            for _ in 0..<15 {
                let x = (trueX[i] + trueX[j]) / 2 + .random(in: -1...1, using: &r), z = Double.random(in: -1...1, using: &r)
                func noise() -> SIMD2<Double> { SIMD2(.random(in: -0.02...0.02, using: &r), .random(in: -0.02...0.02, using: &r)) }
                l.a.append(SIMD2(p.x(x, z), p.z(x, z)) + noise())
                l.b.append(SIMD2(q.x(x, z) + wrong, q.z(x, z)) + noise())
            }
            links.append(l)
        }
        for i in 0..<99 { link(i, 199 - i); link(i, i + 1) }
        for i in stride(from: 0, to: 90, by: 15) { link(i, 190 - i, wrong: 1) }
        let steps = (0..<n - 1).map { abs(trueX[$0 + 1] - trueX[$0]) }
        let moves = try PoseGraph.solve(cx: (0..<n).map { trueX[$0] + drift($0).dx }, cz: (0..<n).map { drift($0).dz }, steps: steps, links: links)
        func gap(_ i: Int, fixed: Bool) -> Double {
            let ends = [i, 199 - i].map { k -> SIMD2<Double> in
                let x = drift(k).x(trueX[i], 0.5), z = drift(k).z(trueX[i], 0.5)
                return fixed ? SIMD2(moves[k].x(x, z), moves[k].z(x, z)) : SIMD2(x, z)
            }
            return simd_distance(ends[0], ends[1])
        }
        XCTAssertGreaterThan((0..<95).map { gap($0, fixed: false) }.max()!, 0.5)
        XCTAssertLessThan((0..<95).map { gap($0, fixed: true) }.max()!, 0.05)
        XCTAssertEqual(0, hypot(moves[0].dx, moves[0].dz), accuracy: 1e-3)
    }

    func testMovingAShotMovesWhatItSees() {
        let shot = Shot(
            rotation: simd_float3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 0.6, -0.8), SIMD3(0, 0.8, 0.6)]), position: SIMD3(2, 1.5, 1),
            fx: 1000, fy: 1000, cx: 500, cy: 500, width: 1000, height: 1000, ground: Plane(a: 0.05, b: -0.03, c: 0.1)
        )
        let move = Move(dx: 0.3, dz: -0.2, turn: 0.1, cx: 2.5, cz: 0)
        let before = SIMD2<Double>(shot.groundAt(620, 400)!), after = SIMD2<Double>(move.apply(shot).groundAt(620, 400)!)
        XCTAssertEqual(move.x(before.x, before.y), after.x, accuracy: 1e-4)
        XCTAssertEqual(move.z(before.x, before.y), after.y, accuracy: 1e-4)
    }

    func testAMarkedPointPullsADriftedWalkTogether() throws {
        // Out and back along a line. The return is recorded 50 cm to the side, and no photos match.
        let cx = (0..<100).map { 0.2 * Double($0 < 50 ? $0 : 99 - $0) }, cz = (0..<100).map { $0 < 50 ? 0 : 0.5 }
        let tie = PoseGraph.Link(i: 0, j: 99, a: [SIMD2(0, 1)], b: [SIMD2(0, 1.5)], sigma: 0.12)
        let moves = try PoseGraph.solve(cx: cx, cz: cz, steps: Array(repeating: 0.2, count: 99), links: [tie])
        XCTAssertEqual(0, moves[99].z(0, 1.5) - moves[0].z(0, 1), accuracy: 0.25)
    }
}
