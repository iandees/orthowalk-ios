import Foundation
import simd

/// A small horizontal move: turn about (cx, cz), then shift. Heights are left alone.
struct Move {
    var dx: Double, dz: Double, turn: Double, cx: Double, cz: Double

    func x(_ x: Double, _ z: Double) -> Double { cos(turn) * (x - cx) - sin(turn) * (z - cz) + cx + dx }
    func z(_ x: Double, _ z: Double) -> Double { sin(turn) * (x - cx) + cos(turn) * (z - cz) + cz + dz }

    private func turned(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let c = Float(cos(turn)), s = Float(sin(turn))
        return SIMD3(c * v.x - s * v.z, v.y, s * v.x + c * v.z)
    }

    private func moved(_ p: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(Float(x(Double(p.x), Double(p.z))), p.y, Float(z(Double(p.x), Double(p.z))))
    }

    func apply(_ shot: Shot) -> Shot {
        var out = shot
        let axes = shot.rotation.transpose // columns are the camera axes in the world
        out.rotation = simd_float3x3(rows: [turned(axes.columns.0), turned(axes.columns.1), turned(axes.columns.2)])
        out.position = moved(shot.position)
        let g = shot.ground, c = Float(cos(turn)), s = Float(sin(turn))
        let a = c * g.a - s * g.b, b = s * g.a + c * g.b
        out.ground = Plane(a: a, b: b, c: g.y(shot.position.x, shot.position.z) - a * out.position.x - b * out.position.z)
        return out
    }

    func apply(_ s: Sighting) -> Sighting {
        var out = s
        out.origin = moved(s.origin)
        out.direction = turned(s.direction)
        return out
    }
}

/// The solved move of each photo, by time.
struct Track {
    var times: [Int64]
    var moves: [Move]

    /// Mean turn, for correcting headings that were averaged over the whole walk.
    var meanTurn: Double { moves.isEmpty ? 0 : moves.reduce(0) { $0 + $1.turn } / Double(moves.count) }

    func at(_ t: Int64) -> Move { moves[times.indices.min { abs(times[$0] - t) < abs(times[$1] - t) }!] }

    /// Moves a place the phone was at time `t`, blending between the photos before and after.
    func place(_ t: Int64, _ x: Double, _ z: Double) -> (Double, Double) {
        guard let after = times.firstIndex(where: { $0 >= t }) else {
            let m = moves[moves.count - 1]
            return (m.x(x, z), m.z(x, z))
        }
        let b = moves[after]
        if after == 0 { return (b.x(x, z), b.z(x, z)) }
        let a = moves[after - 1]
        let f = Double(t - times[after - 1]) / Double(max(times[after] - times[after - 1], 1))
        return (a.x(x, z) * (1 - f) + b.x(x, z) * f, a.z(x, z) * (1 - f) + b.z(x, z) * f)
    }
}

struct Failure: LocalizedError {
    var errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// Finds the move of each photo that best lines up matched ground points, while trusting ARKit from
/// one photo to the next. Robust Gauss-Newton; the sparse system is solved by conjugate gradients.
enum PoseGraph {
    /// The same ground points (x, z) as located by photo `i` and by photo `j`.
    struct Link {
        var i: Int, j: Int
        var a: [SIMD2<Double>], b: [SIMD2<Double>]
        /// Set for points the user marked, which are far fewer and rougher than image matches.
        var sigma: Double?
    }

    private static let matchSigma = 0.03
    /// Matches still this far apart (metres) once solved are false, such as one paving slab taken for the next.
    private static let falseMatch = 0.2
    /// The same for marked points: still this far apart, they were probably different things.
    private static let falseTie = 0.4

    /// `steps` are the distances walked between consecutive photos.
    static func solve(cx: [Double], cz: [Double], steps: [Double], links: [Link]) throws -> [Move] {
        let n = cx.count
        func moves(_ v: [SIMD3<Double>]) -> [Move] {
            (0..<n).map { Move(dx: v[$0].x, dz: v[$0].y, turn: v[$0].z, cx: cx[$0], cz: cz[$0]) }
        }
        var v = [SIMD3<Double>](repeating: .zero, count: n) // dx, dz, turn
        if n < 2 || links.isEmpty { return moves(v) }
        let ends = links.map { ($0.i, $0.j) } + (0..<n - 1).map { ($0, $0 + 1) }
        var diagonal = [simd_double3x3](), off = [simd_double3x3](), rhs = [SIMD3<Double>]()

        /// Adds one scalar residual that depends on photos i and j to the normal equations.
        func add(_ e: Int, _ ja: SIMD3<Double>, _ jb: SIMD3<Double>, _ residual: Double, trusted: Bool = false) {
            // Damping keeps false matches from dragging the map. What the user marked is taken at its word.
            let w = trusted ? 1 : 1 / sqrt(1 + residual * residual)
            let (i, j) = ends[e]
            rhs[i] -= w * residual * ja
            rhs[j] -= w * residual * jb
            diagonal[i] += outer(w * ja, ja)
            diagonal[j] += outer(w * jb, jb)
            off[e] += outer(w * ja, jb)
        }

        var dropped = [Bool](repeating: false, count: links.count)
        var checked = false
        for round in 0..<60 {
            diagonal = Array(repeating: simd_double3x3(), count: n)
            off = Array(repeating: simd_double3x3(), count: ends.count)
            rhs = Array(repeating: .zero, count: n)
            for (e, l) in links.enumerated() where !dropped[e] {
                let weight = 1 / (l.sigma ?? matchSigma * sqrt(Double(l.a.count) / 6))
                let vi = v[l.i], vj = v[l.j]
                let ci = cos(vi.z), si = sin(vi.z), cj = cos(vj.z), sj = sin(vj.z)
                for k in l.a.indices {
                    let ax = l.a[k].x - cx[l.i], az = l.a[k].y - cz[l.i]
                    let bx = l.b[k].x - cx[l.j], bz = l.b[k].y - cz[l.j]
                    let rx = ci * ax - si * az + cx[l.i] + vi.x - (cj * bx - sj * bz + cx[l.j] + vj.x)
                    let rz = si * ax + ci * az + cz[l.i] + vi.y - (sj * bx + cj * bz + cz[l.j] + vj.y)
                    add(e, SIMD3(weight, 0, weight * (-si * ax - ci * az)), SIMD3(-weight, 0, -weight * (-sj * bx - cj * bz)),
                        weight * rx, trusted: l.sigma != nil)
                    add(e, SIMD3(0, weight, weight * (ci * ax - si * az)), SIMD3(0, -weight, -weight * (cj * bx - sj * bz)),
                        weight * rz, trusted: l.sigma != nil)
                }
            }
            for i in 0..<n - 1 {
                let shift = 1 / (0.01 + 0.02 * steps[i]), turn = 1 / (0.004 + 0.004 * steps[i])
                for (k, weight) in [shift, shift, turn].enumerated() {
                    var ja = SIMD3<Double>.zero, jb = SIMD3<Double>.zero
                    ja[k] = -weight; jb[k] = weight
                    add(links.count + i, ja, jb, weight * (v[i + 1][k] - v[i][k]))
                }
            }
            diagonal[0] += simd_double3x3(diagonal: SIMD3(repeating: 1e6)) // The first photo stays put.
            rhs[0] -= 1e6 * v[0]

            let step = conjugateGradient(diagonal, ends, off, rhs)
            var largest = 0.0
            for k in v.indices {
                v[k] += step[k]
                largest = max(largest, simd_reduce_max(abs(step[k])))
            }
            if largest < 1e-4 || (!checked && round == 30) {
                if checked { break }
                checked = true
                let now = moves(v)
                for (e, l) in links.enumerated() { dropped[e] = error(l, now) > (l.sigma == nil ? falseMatch : falseTie) }
                if !dropped.contains(true) { break }
            }
        }
        guard v.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
            throw Failure("Lining up the photos did not converge")
        }
        return moves(v)
    }

    /// Mean distance between where the two photos now put the same points.
    private static func error(_ l: Link, _ moves: [Move]) -> Double {
        let p = moves[l.i], q = moves[l.j]
        var sum = 0.0
        for (a, b) in zip(l.a, l.b) { sum += hypot(p.x(a.x, a.y) - q.x(b.x, b.y), p.z(a.x, a.y) - q.z(b.x, b.y)) }
        return sum / Double(l.a.count)
    }

    /// a * transpose(b)
    private static func outer(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> simd_double3x3 {
        simd_double3x3(columns: (a * b.x, a * b.y, a * b.z))
    }

    private static func conjugateGradient(
        _ diagonal: [simd_double3x3], _ ends: [(Int, Int)], _ off: [simd_double3x3], _ rhs: [SIMD3<Double>]
    ) -> [SIMD3<Double>] {
        func dot(_ a: [SIMD3<Double>], _ b: [SIMD3<Double>]) -> Double {
            var s = 0.0
            for k in a.indices { s += simd_dot(a[k], b[k]) }
            return s
        }
        let n = diagonal.count
        let inverse = diagonal.map(\.inverse)
        var x = [SIMD3<Double>](repeating: .zero, count: n), r = rhs
        var z = (0..<n).map { inverse[$0] * r[$0] }
        var d = z, ap = x
        var rz = dot(r, z)
        let target = rz * 1e-16
        for _ in 0..<6 * n + 50 {
            if rz <= target || rz == 0 { break }
            for i in 0..<n { ap[i] = diagonal[i] * d[i] }
            for (e, (i, j)) in ends.enumerated() {
                ap[i] += off[e] * d[j]
                ap[j] += d[i] * off[e] // transpose(off) * d
            }
            let alpha = rz / dot(d, ap)
            for k in 0..<n {
                x[k] += alpha * d[k]
                r[k] -= alpha * ap[k]
                z[k] = inverse[k] * r[k]
            }
            let next = dot(r, z)
            let beta = next / rz
            for k in 0..<n { d[k] = z[k] + beta * d[k] }
            rz = next
        }
        return x
    }
}
