import Foundation
import simd

/// Ground modelled as y = a*x + b*z + c in the ARKit world frame (metres, +Y up).
struct Plane: Equatable {
    var a: Float, b: Float, c: Float

    func y(_ x: Float, _ z: Float) -> Float { a * x + b * z + c }
}

/// A square of ground in the AR world: x in [i, i+1) * meters, z in [j, j+1) * meters.
struct TileKey: Hashable {
    var i: Int, j: Int

    static let px = 512
    static let meters: Float = 5.12 // 1 cm per pixel
    static let bytes = px * px * 4

    static func index(_ v: Double) -> Int { Int((v / Double(meters)).rounded(.down)) }
    static func index(_ v: Float) -> Int { Int((v / meters).rounded(.down)) }
}

/// A camera image and everything needed to project ground points into it.
struct Shot {
    /// World to camera. The camera looks along -Z with +X right and +Y up in the unrotated sensor image.
    var rotation: simd_float3x3
    var position: SIMD3<Float>
    var fx: Float, fy: Float, cx: Float, cy: Float
    var width: Float, height: Float
    var ground: Plane

    /// Up to about 65 degrees off vertical.
    static let minCos: Float = 0.42

    var heightAboveGround: Float { position.y - ground.y(position.x, position.z) }

    /// 0 when the ground point isn't usefully visible, else (height / distance)^3 in (0, 1].
    func quality(_ x: Float, _ z: Float) -> Float {
        let d = SIMD3(x, ground.y(x, z), z) - position
        let p = rotation * d
        let depth = -p.z
        if depth < 0.1 { return 0 }
        let u = cx + fx * p.x / depth, v = cy - fy * p.y / depth
        if u < 0 || v < 0 || u > width || v > height { return 0 }
        let c = heightAboveGround / simd_length(d)
        return c < Self.minCos ? 0 : c * c * c
    }

    /// World direction through an image pixel, scaled so its length along the camera axis is 1.
    func ray(_ u: Float, _ v: Float) -> SIMD3<Float> {
        SIMD3((u - cx) / fx, -(v - cy) / fy, -1) * rotation // same as transpose(rotation) * vector
    }

    /// Depth at which a ``ray(_:_:)`` meets the ground, or nil if it is near or above the horizon.
    func groundDepth(_ dir: SIMD3<Float>) -> Float? {
        let down = ground.a * dir.x + ground.b * dir.z - dir.y
        return down < 0.05 ? nil : heightAboveGround / down
    }

    /// Where the ray through an image pixel meets the ground plane, as (x, z).
    func groundAt(_ u: Float, _ v: Float) -> SIMD2<Float>? {
        let dir = ray(u, v)
        guard let t = groundDepth(dir) else { return nil }
        return SIMD2(position.x + t * dir.x, position.z + t * dir.z)
    }
}

/// Depth along the camera axis in millimetres (0 = unknown), with depth pixel -> image pixel mapping.
struct DepthMap {
    var width: Int, height: Int
    var mm: [UInt16]
    /// Affine: dot((col, row, 1), imageU).
    var imageU: SIMD3<Float>, imageV: SIMD3<Float>

    func image(_ col: Float, _ row: Float) -> SIMD2<Float> {
        let p = SIMD3(col, row, 1)
        return SIMD2(simd_dot(imageU, p), simd_dot(imageV, p))
    }

    /// Median depth in metres around an image pixel, or nil if unknown there.
    func at(_ u: Float, _ v: Float) -> Float? {
        let det = imageU.x * imageV.y - imageU.y * imageV.x
        let du = u - imageU.z, dv = v - imageV.z
        let c = (du * imageV.y - dv * imageU.y) / det, r = (dv * imageU.x - du * imageV.x) / det
        guard abs(c) < 1e6, abs(r) < 1e6 else { return nil }
        let col = Int(c.rounded(.down)), row = Int(r.rounded(.down))
        var near: [UInt16] = []
        for r in row - 1...row + 1 where r >= 0 && r < height {
            for c in col - 1...col + 1 where c >= 0 && c < width && mm[r * width + c] > 0 {
                near.append(mm[r * width + c])
            }
        }
        if near.isEmpty { return nil }
        near.sort()
        return Float(near[near.count / 2]) / 1000
    }
}

/// Small seedable generator, so anything random can be repeated.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(_ seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
