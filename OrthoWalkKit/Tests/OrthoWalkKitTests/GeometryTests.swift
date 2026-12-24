import XCTest
import simd
@testable import OrthoWalkKit

func shotDown(x: Float = 1, height: Float = 1.5, z: Float = 1) -> Shot {
    // Straight down, with the top of the image towards -Z.
    Shot(
        rotation: simd_float3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0)]), position: SIMD3(x, height, z),
        fx: 1000, fy: 1000, cx: 500, cy: 500, width: 1000, height: 1000, ground: Plane(a: 0, b: 0, c: 0)
    )
}

final class GroundTests: XCTestCase {
    func testFindsSlopedGroundDespiteClutter() {
        var r = SplitMix64(1)
        let truth = Plane(a: 0.05, b: -0.02, c: -7)
        let pts = (0..<500).map { p -> SIMD3<Float> in
            let x = 100 + Float.random(in: 0..<3, using: &r), z = -50 + Float.random(in: 0..<3, using: &r)
            return SIMD3(x, p % 4 == 0 ? .random(in: 0..<1, using: &r) : truth.y(x, z) + .random(in: -0.01...0.01, using: &r), z)
        }
        var g = GroundEstimator(seed: 1)
        let fit = g.fit(pts, camera: SIMD3(101, truth.y(101, -49) + 1.5, -49))!
        XCTAssertEqual(truth.y(101, -49), fit.y(101, -49), accuracy: 0.01)
        XCTAssertEqual(0.05, fit.a, accuracy: 0.01)
    }

    func testRejectsWalls() {
        var r = SplitMix64(2)
        let pts = (0..<300).map { _ in SIMD3<Float>(1, .random(in: -1.5...0.5, using: &r), .random(in: -1.5...0.5, using: &r)) }
        var g = GroundEstimator(seed: 2)
        XCTAssertNil(g.fit(pts, camera: .zero))
    }

    /// Floor at y=0 and a sofa top at 0.4 m, with `sofa` the share of points on the sofa; camera at 1.2 m.
    private func see(_ g: inout GroundEstimator, _ r: inout SplitMix64, sofa: Float, frames: Int) {
        for _ in 0..<frames {
            let pts = (0..<400).map { _ in
                SIMD3<Float>(
                    .random(in: 0..<1.5, using: &r),
                    (.random(in: 0..<1, using: &r) < sofa ? 0.4 : 0) + .random(in: -0.025...0.025, using: &r),
                    .random(in: 0..<1.5, using: &r)
                )
            }
            g.update(pts, camera: SIMD3(0.75, 1.2, 0.75))
        }
    }

    func testGroundStaysOnFloorWhenSofaFillsTheView() {
        var r = SplitMix64(4), g = GroundEstimator(seed: 4)
        see(&g, &r, sofa: 0, frames: 30)
        see(&g, &r, sofa: 0.75, frames: 200)
        see(&g, &r, sofa: 1, frames: 30)
        XCTAssertEqual(0, g.plane!.y(0.75, 0.75), accuracy: 0.02)
        XCTAssertLessThan(hypot(g.plane!.a, g.plane!.b), 0.02)
    }

    func testGroundDropsFromSofaToFloorAndEventuallyAcceptsAStepUp() {
        var r = SplitMix64(5), g = GroundEstimator(seed: 5)
        see(&g, &r, sofa: 1, frames: 10)
        XCTAssertEqual(0.4, g.plane!.y(0.75, 0.75), accuracy: 0.02)
        see(&g, &r, sofa: 0.3, frames: 15)
        XCTAssertEqual(0, g.plane!.y(0.75, 0.75), accuracy: 0.03)
        see(&g, &r, sofa: 1, frames: 60)
        XCTAssertEqual(0.4, g.plane!.y(0.75, 0.75), accuracy: 0.03)
    }
}

/// Ray-casts a 40 cm cube on flat ground, seen from 1.5 m up with the camera tilted 35° forward.
final class SurfaceMeshTests: XCTestCase {
    private let shot: Shot = {
        let c = cos(Float(35) * .pi / 180), s = sin(Float(35) * .pi / 180)
        return Shot(
            rotation: simd_float3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, s, -c), SIMD3(0, c, s)]), position: SIMD3(0, 1.5, 0),
            fx: 1400, fy: 1400, cx: 960, cy: 540, width: 1920, height: 1080, ground: Plane(a: 0, b: 0, c: 0)
        )
    }()

    private func scene(box: Bool, noise: Float) -> DepthMap {
        var r = SplitMix64(3)
        let x: ClosedRange<Float> = -0.2...0.2, z: ClosedRange<Float> = -1.3 ... -0.9
        let mm = (0..<160 * 90).map { i -> UInt16 in
            let dir = shot.ray((Float(i % 160) + 0.5) * 12, (Float(i / 160) + 0.5) * 12)
            var d = 1.5 / -dir.y
            if box {
                let top = 1.1 / -dir.y
                if x.contains(top * dir.x) && z.contains(top * dir.z) { d = top }
                let front = z.upperBound / dir.z
                if front > 0, x.contains(front * dir.x), (0...0.4).contains(1.5 + front * dir.y) { d = min(d, front) }
            }
            return UInt16(d * (1 + .random(in: -noise...noise, using: &r)) * 1000)
        }
        return DepthMap(width: 160, height: 90, mm: mm, imageU: SIMD3(12, 0, 0), imageV: SIMD3(0, 12, 0))
    }

    /// Height of the surface covering a spot, if any.
    private func covered(_ mesh: SurfaceMesh, _ px: Float, _ pz: Float) -> Float? {
        for t in stride(from: 0, to: mesh.indices.count, by: 3) {
            let v = (0..<3).map { mesh.vertices[Int(mesh.indices[t + $0])] }
            func side(_ p: SIMD3<Float>, _ q: SIMD3<Float>) -> Float { (q.x - p.x) * (pz - p.z) - (q.z - p.z) * (px - p.x) }
            let e = [side(v[0], v[1]), side(v[1], v[2]), side(v[2], v[0])]
            if e.allSatisfy({ $0 >= 0 }) || e.allSatisfy({ $0 <= 0 }) { return v[0].y }
        }
        return nil
    }

    func testNoisyFlatGroundSnapsToThePlane() {
        let mesh = SurfaceMesh(shot: shot, depth: scene(box: false, noise: 0.02))
        XCTAssertGreaterThan(mesh.indices.count, 160 * 90 * 4)
        XCTAssertLessThan(mesh.indices.map { abs(mesh.vertices[Int($0)].y) }.max()!, 1e-3)
    }

    func testBoxTopIsInPlaceAndItsShadowIsEmpty() {
        let mesh = SurfaceMesh(shot: shot, depth: scene(box: true, noise: 0.003))
        XCTAssertEqual(0.4, covered(mesh, 0, -1.1)!, accuracy: 0.02)
        XCTAssertEqual(0.4, covered(mesh, 0.15, -1.2)!, accuracy: 0.02)
        // Flat projection would smear the top back to about z = -1.3 * 1.5 / 1.1 = -1.77.
        XCTAssertNil(covered(mesh, 0, -1.55))
        XCTAssertEqual(0, covered(mesh, 0.5, -1.1)!, accuracy: 1e-3)
        XCTAssertEqual(0, covered(mesh, 0, -0.7)!, accuracy: 1e-3)
        XCTAssertEqual(-1.05, shot.groundAt(960, 540)!.y, accuracy: 0.01)
    }
}
