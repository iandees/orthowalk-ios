import Foundation
import simd

/// Tracks the local ground plane from noisy 3D points. Once found, the plane is followed using only
/// points near it, so a bench or car filling the view doesn't become "ground". It moves to another
/// surface only if that is lower, or if the current one has been out of view. The frame counts assume
/// about 30 updates a second.
struct GroundEstimator {
    private(set) var plane: Plane?
    private var random: SplitMix64
    private var lowerSeen = 0
    private var unsupported = 0

    static let minPoints = 20
    private static let inlier: Float = 0.04
    private static let heights: ClosedRange<Float> = 0.3...3
    private static let maxStep: Float = 0.12
    private static let trackBand: Float = 0.08
    private static let smooth: Float = 0.2
    private static let smoothSlope: Float = 0.05
    private static let lowerFrames = 8
    private static let lostFrames = 45 // about 1.5 s
    private static let levelPrior = 0.01 // m^2; slight against the ~0.1 m^2 spread of a normal view
    private static let maxSlope: Float = 0.27 // 15 degrees
    private static let minUp = cos(Float(15) * .pi / 180)

    init(seed: UInt64 = .random(in: .min ... .max)) { random = SplitMix64(seed) }

    /// The camera position bounds plausible ground heights.
    mutating func update(_ pts: [SIMD3<Float>], camera: SIMD3<Float>) {
        if pts.count < Self.minPoints { return }
        let candidate = fit(pts, camera: camera)
        guard let old = plane else {
            plane = candidate
            return
        }
        let lower = candidate.map { $0.y(camera.x, camera.z) < old.y(camera.x, camera.z) - Self.maxStep } ?? false
        lowerSeen = lower ? lowerSeen + 1 : 0
        let near = pts.filter { abs($0.y - old.y($0.x, $0.z)) < Self.trackBand }
        unsupported = near.count < max(Self.minPoints, Int(Float(pts.count) * 0.15)) ? unsupported + 1 : 0
        if lowerSeen >= Self.lowerFrames || (unsupported >= Self.lostFrames && candidate != nil) {
            plane = candidate
            lowerSeen = 0
            unsupported = 0
        } else if unsupported == 0 {
            let fit = Self.leastSquares(near)
            if hypot(fit.a, fit.b) > Self.maxSlope { return }
            let a = old.a + Self.smoothSlope * (fit.a - old.a)
            let b = old.b + Self.smoothSlope * (fit.b - old.b)
            // Blend heights where the points are, not under the camera, to avoid extrapolating slope noise.
            let m = near.reduce(SIMD3<Float>.zero, +) / Float(near.count)
            let y = old.y(m.x, m.z) + Self.smooth * (fit.y(m.x, m.z) - old.y(m.x, m.z))
            plane = Plane(a: a, b: b, c: y - a * m.x - b * m.z)
        }
    }

    mutating func fit(_ pts: [SIMD3<Float>], camera: SIMD3<Float>) -> Plane? {
        if pts.count < Self.minPoints { return nil }
        var best = 0
        var found = Plane(a: 0, b: 0, c: 0)
        for _ in 0..<60 {
            let i = pts[Int.random(in: pts.indices, using: &random)]
            let j = pts[Int.random(in: pts.indices, using: &random)]
            let k = pts[Int.random(in: pts.indices, using: &random)]
            let n = simd_cross(j - i, k - i)
            let len = simd_length(n)
            if len < 1e-4 || abs(n.y) / len < Self.minUp { continue }
            let a = -n.x / n.y, b = -n.z / n.y
            let p = Plane(a: a, b: b, c: i.y - a * i.x - b * i.z)
            if !Self.heights.contains(camera.y - p.y(camera.x, camera.z)) { continue }
            var count = 0
            for q in pts where abs(q.y - p.y(q.x, q.z)) < Self.inlier { count += 1 }
            if count > best { best = count; found = p }
        }
        if Float(best) < Float(pts.count) * 0.4 || best < Self.minPoints { return nil }
        return Self.leastSquares(pts.filter { abs($0.y - found.y($0.x, $0.z)) < Self.inlier })
    }

    /// Centred on the mean for conditioning, and pulled gently towards level: gravity is well known.
    private static func leastSquares(_ use: [SIMD3<Float>]) -> Plane {
        var m = SIMD3<Double>.zero
        for p in use { m += SIMD3<Double>(p) }
        m /= Double(use.count)
        var xx = levelPrior * Double(use.count), zz = xx
        var xz = 0.0, xy = 0.0, zy = 0.0
        for p in use {
            let d = SIMD3<Double>(p) - m
            xx += d.x * d.x; xz += d.x * d.z; zz += d.z * d.z; xy += d.x * d.y; zy += d.z * d.y
        }
        let det = xx * zz - xz * xz
        let a = (xy * zz - zy * xz) / det, b = (zy * xx - xy * xz) / det
        return Plane(a: Float(a), b: Float(b), c: Float(m.y - a * m.x - b * m.z))
    }
}
