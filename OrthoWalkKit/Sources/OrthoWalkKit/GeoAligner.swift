import Foundation

func radians(_ d: Double) -> Double { d * .pi / 180 }
func degrees(_ r: Double) -> Double { r * 180 / .pi }

/// Small-area east/north metres around an origin, on the WGS84 ellipsoid.
struct LocalFrame {
    let lat0: Double, lon0: Double
    private let mPerLat: Double, mPerLon: Double

    init(_ lat0: Double, _ lon0: Double) {
        self.lat0 = lat0
        self.lon0 = lon0
        let a = 6378137.0, e2 = 0.00669437999014
        let s = sin(radians(lat0)), w = 1 - e2 * s * s
        mPerLat = radians(1) * a * (1 - e2) / (w * sqrt(w))
        mPerLon = radians(1) * a / sqrt(w) * cos(radians(lat0))
    }

    func east(_ lon: Double) -> Double { (lon - lon0) * mPerLon }
    func north(_ lat: Double) -> Double { (lat - lat0) * mPerLat }
    func lon(_ east: Double) -> Double { lon0 + east / mPerLon }
    func lat(_ north: Double) -> Double { lat0 + north / mPerLat }
}

enum Mercator {
    static let r = 6378137.0
    static func x(_ lon: Double) -> Double { r * radians(lon) }
    static func y(_ lat: Double) -> Double { r * log(tan(.pi / 4 + radians(lat) / 2)) }
    static func lon(_ x: Double) -> Double { degrees(x / r) }
    static func lat(_ y: Double) -> Double { degrees(2 * atan(exp(y / r)) - .pi / 2) }
}

/// Maps ARKit world (x, z) to geographic coordinates: (e, n) = scale * Rot(yaw) * (x, -z) + (te, tn).
/// The scale stays 1 unless the map is lined up with imagery by hand.
struct Alignment {
    var frame: LocalFrame
    var yaw: Double, te: Double, tn: Double
    var fixes: Int
    var rmsMeters: Double
    var scale = 1.0

    func lon(_ x: Double, _ z: Double) -> Double { frame.lon(scale * (cos(yaw) * x + sin(yaw) * z) + te) }
    func lat(_ x: Double, _ z: Double) -> Double { frame.lat(scale * (sin(yaw) * x - cos(yaw) * z) + tn) }
    func arX(_ e: Double, _ n: Double) -> Double { (cos(yaw) * (e - te) + sin(yaw) * (n - tn)) / scale }
    func arZ(_ e: Double, _ n: Double) -> Double { (sin(yaw) * (e - te) - cos(yaw) * (n - tn)) / scale }
}

/// Fits the ARKit track to GPS fixes (rotation + translation, scale fixed at 1). GPS error is strongly
/// correlated over tens of seconds, so on short walks it says little about rotation; the averaged
/// compass heading acts as a prior and GPS takes over as the walk gets longer.
struct GeoAligner {
    struct Fix {
        var x: Double, z: Double, lat: Double, lon: Double, accuracy: Double
        /// Nanoseconds on the same clock as the camera frames.
        var t: Int64 = 0
    }

    private var fixes: [Fix] = []
    private var sinSum = 0.0, cosSum = 0.0
    private var compassCount = 0

    /// Treat ten 1 Hz fixes as about one independent measurement.
    private static let gpsIndependence = 0.1
    /// Phones sometimes claim 0.5 m for a few fixes; believing that lets them outvote all the others.
    private static let bestAccuracy = 3.0
    private static let compassSigma = radians(10)

    var hasCompass: Bool { compassCount > 0 }

    mutating func addFix(_ fix: Fix) { fixes.append(fix) }

    /// One estimate of the AR-to-east/north yaw (radians, counter-clockwise, true north).
    mutating func addCompassYaw(_ yaw: Double) {
        sinSum += sin(yaw); cosSum += cos(yaw); compassCount += 1
    }

    /// A copy with the walked path corrected for tracking drift.
    func corrected(_ track: Track) -> GeoAligner {
        var out = self
        for i in fixes.indices {
            (out.fixes[i].x, out.fixes[i].z) = track.place(fixes[i].t, fixes[i].x, fixes[i].z)
        }
        // Turning the AR world by some angle in (x, z) adds that angle to its yaw.
        let c = cos(track.meanTurn), s = sin(track.meanTurn)
        out.sinSum = sinSum * c + cosSum * s
        out.cosSum = cosSum * c - sinSum * s
        return out
    }

    func solve() -> Alignment? {
        guard let first = fixes.first else { return nil }
        let frame = LocalFrame(first.lat, first.lon)
        func weight(_ f: Fix) -> Double {
            let a = max(f.accuracy, Self.bestAccuracy)
            return Self.gpsIndependence / (a * a)
        }
        var sw = 0.0, mx = 0.0, my = 0.0, me = 0.0, mn = 0.0
        for f in fixes {
            let w = weight(f)
            sw += w; mx += w * f.x; my -= w * f.z
            me += w * frame.east(f.lon); mn += w * frame.north(f.lat)
        }
        mx /= sw; my /= sw; me /= sw; mn /= sw
        // Residual cost as a function of yaw is const - 2 * (p*cos + q*sin).
        var p = 0.0, q = 0.0, spread = 0.0
        for f in fixes {
            let w = weight(f)
            let x = f.x - mx, y = -f.z - my
            let e = frame.east(f.lon) - me, n = frame.north(f.lat) - mn
            p += w * (x * e + y * n); q += w * (x * n - y * e)
            spread = max(spread, hypot(x, y))
        }
        let yaw: Double
        if compassCount > 0 {
            let prior = atan2(sinSum, cosSum)
            yaw = Self.minimize { t in
                let d = Self.wrap(t - prior)
                return -2 * (p * cos(t) + q * sin(t)) + d * d / (Self.compassSigma * Self.compassSigma)
            }
        } else if spread > 5 {
            yaw = atan2(q, p)
        } else {
            return nil // No way to know which way is north.
        }
        let c = cos(yaw), s = sin(yaw)
        let te = me - (c * mx - s * my), tn = mn - (s * mx + c * my)
        var sq = 0.0
        for f in fixes {
            let de = c * f.x + s * f.z + te - frame.east(f.lon)
            let dn = s * f.x - c * f.z + tn - frame.north(f.lat)
            sq += de * de + dn * dn
        }
        return Alignment(frame: frame, yaw: yaw, te: te, tn: tn, fixes: fixes.count, rmsMeters: sqrt(sq / Double(fixes.count)))
    }

    /// Coarse scan then local refinement; the cost can have two minima, so no plain descent.
    private static func minimize(_ cost: (Double) -> Double) -> Double {
        var best = 0.0, step = radians(2), bestCost = Double.infinity
        func consider(_ t: Double) {
            let v = cost(t)
            if v < bestCost { bestCost = v; best = t }
        }
        for i in 0..<180 { consider(Double(i) * step) }
        while step > 1e-6 {
            step /= 2
            let from = best
            consider(from - step)
            consider(from + step)
        }
        return wrap(best)
    }

    static func wrap(_ a: Double) -> Double { atan2(sin(a), cos(a)) }

    /// Yaw from a compass heading (degrees clockwise from true north) and the direction in the AR
    /// world that the top of the phone pointed at that moment. Nil if the phone was too upright.
    static func yaw(heading: Double, top: SIMD3<Float>) -> Double? {
        if hypot(top.x, top.z) < 0.5 { return nil }
        return wrap(.pi / 2 - radians(heading) - atan2(Double(-top.z), Double(top.x)))
    }
}
