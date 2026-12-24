import Foundation
import simd

/// The surface seen by one shot, as world-space triangles ready to be drawn from directly above.
/// Raised objects sit where they really are, and ground hidden behind them is simply absent.
struct SurfaceMesh {
    var vertices: [SIMD3<Float>]
    var indices: [UInt32]
    /// Whether each vertex belongs to any triangle.
    var used: [Bool]

    private static let flatCols = 160
    private static let flatRows = 120
    /// Neighbouring samples further apart than this are different surfaces.
    private static let maxDepthRatio: Float = 1.06
    /// Faces steeper than ~70 degrees are object sides or smoothed depth edges, not ortho content.
    private static let minUp: Float = 0.35

    /// With no `depth`, assumes everything lies on the ground plane.
    init(shot: Shot, depth: DepthMap?) {
        let cols = depth?.width ?? Self.flatCols, rows = depth?.height ?? Self.flatRows
        var vertices = [SIMD3<Float>](repeating: .zero, count: cols * rows)
        var range = [Float](repeating: 0, count: cols * rows) // 0 = unusable
        for row in 0..<rows {
            for col in 0..<cols {
                let i = row * cols + col
                let s = Float(col) + 0.5, t = Float(row) + 0.5
                let at = depth?.image(s, t) ?? SIMD2(s / Float(cols) * shot.width, t / Float(rows) * shot.height)
                let dir = shot.ray(at.x, at.y)
                if -dir.y / simd_length(dir) < Shot.minCos { continue }
                guard let onGround = shot.groundDepth(dir) else { continue }
                var d = onGround
                if let depth {
                    let measured = Float(depth.mm[i]) / 1000
                    if measured < 0.15 { continue }
                    let p = shot.position + measured * dir
                    let height = abs(p.y - shot.ground.y(p.x, p.z))
                    // Snap to the plane within depth noise, easing off so surfaces don't tear. These are the
                    // figures measured for ARCore depth on a Pixel 10 Pro; LiDAR should be no worse.
                    let noise = max(0.06, 0.02 * measured * measured)
                    d += min(max((height - noise) / noise, 0), 1) * (measured - onGround)
                }
                range[i] = d
                vertices[i] = shot.position + d * dir
            }
        }

        var indices: [UInt32] = []
        indices.reserveCapacity((cols - 1) * (rows - 1) * 6)
        var used = [Bool](repeating: false, count: cols * rows)
        func triangle(_ a: Int, _ b: Int, _ c: Int) {
            let near = min(range[a], range[b], range[c])
            if near <= 0 || max(range[a], range[b], range[c]) > near * Self.maxDepthRatio { return }
            let p = vertices[a]
            let n = simd_cross(vertices[b] - p, vertices[c] - p)
            let up = simd_dot(n, shot.position - p) < 0 ? -n.y : n.y
            guard up > Self.minUp * simd_length(n) else { return }
            indices.append(UInt32(a)); indices.append(UInt32(b)); indices.append(UInt32(c))
            used[a] = true; used[b] = true; used[c] = true
        }
        for row in 0..<rows - 1 {
            for col in 0..<cols - 1 {
                let i = row * cols + col
                triangle(i, i + 1, i + cols)
                triangle(i + 1, i + cols + 1, i + cols)
            }
        }
        self.vertices = vertices
        self.indices = indices
        self.used = used
    }
}
