import Foundation
import simd

/// What a pin marks. `tags` are OSM tags; shape points such as corners have none.
struct PinType: Equatable, Hashable {
    var label: String
    var tags: [String: String] = [:]

    static let other = PinType(label: "Other")
    static let presets = [
        PinType(label: "Tree", tags: ["natural": "tree"]),
        PinType(label: "Building corner"),
        PinType(label: "Path point"),
        PinType(label: "Bench", tags: ["amenity": "bench"]),
        PinType(label: "Street lamp", tags: ["highway": "street_lamp"]),
        PinType(label: "Fire hydrant", tags: ["emergency": "fire_hydrant"]),
    ]
}

/// One look at a pin: a ray from the camera and how far along it the target seemed to be. A placement
/// on the map is a sighting from straight above, and overrides everything before it.
struct Sighting {
    var origin: SIMD3<Float>
    /// Unit vector in the AR world.
    var direction: SIMD3<Float>
    var range: Float, rangeSigma: Float
    var onMap = false
    /// When it was made, in nanoseconds on the camera's clock.
    var t: Int64 = 0
    /// Set if this put the pin somewhere else, so earlier sightings no longer count.
    var restart = false

    var target: SIMD3<Float> { origin + range * direction }

    /// Roughly how well this one sighting places its target on the ground, in metres.
    var spread: Float {
        onMap ? rangeSigma : max(rangeSigma * hypot(direction.x, direction.z), Pin.angleSigma * range + Pin.minSigma)
    }

    func gap(_ other: Sighting) -> Float { hypot(target.x - other.target.x, target.z - other.target.z) }
}

/// Position in the AR world's horizontal plane, with a one-sigma radius relative to the mosaic.
struct PinFix: Equatable { var x: Float, z: Float, sigma: Float }

struct Pin {
    let id: Int
    var type: PinType
    private(set) var fix: PinFix
    private var sightings: [Sighting]

    /// Finger placement plus tracking error, in radians, and a floor in metres.
    static let angleSigma: Float = 0.012
    static let minSigma: Float = 0.03
    /// Vaguer sightings than this say nothing about drift.
    private static let maxTieSpread: Float = 0.4
    /// Drift is rarely more than this many metres.
    private static let maxTieGap: Float = 1
    /// A pin moved within this long of the last sighting was aimed wrong.
    private static let misaimNanos: Int64 = 20_000_000_000
    /// A drag this far (metres) that also fits this badly was aimed at something else.
    private static let minJump: Float = 0.4
    private static let maxMisfit = 9.0

    init(id: Int, type: PinType, first: Sighting) {
        self.id = id
        self.type = type
        sightings = [first]
        fix = Self.solve([first])
    }

    var name: String { "\(type.label) \(id)" }
    var y: Float { sightings[sightings.count - 1].target.y }
    var views: Int { Self.active(sightings).count }
    var canUndo: Bool { sightings.count > 1 }
    /// Horizontal (x, z) offsets from the pin to each place it was sighted from.
    var viewpoints: [SIMD2<Float>] {
        Self.active(sightings).filter { !$0.onMap }.map { SIMD2($0.origin.x - fix.x, $0.origin.z - fix.z) }
    }

    /// Returns true if the sighting is so far off that it moves the pin instead of refining it.
    @discardableResult
    mutating func add(_ s: Sighting) -> Bool {
        let alone = Self.solve([s])
        let moved = !s.onMap && hypot(alone.x - fix.x, alone.z - fix.z) > Self.minJump
            && Self.fit(Self.active(sightings) + [s]).misfit > Self.maxMisfit
        var s = s
        if moved { s.restart = true }
        sightings.append(s)
        fix = Self.solve(sightings)
        return moved
    }

    /// A copy with every sighting changed by `change`, which is expected to take out drift. Which
    /// sightings belong together is judged again, so ones that only drift kept apart are combined.
    func map(_ change: (Sighting) -> Sighting) -> Pin {
        let changed = sightings[lastMisaim...].map { s in
            var s = change(s)
            s.restart = false
            return s
        }
        var copy = Pin(id: id, type: type, first: changed[0])
        for s in changed.dropFirst() { copy.add(s) }
        return copy
    }

    /// Sightings of the same thing made a while apart. Wherever they disagree, tracking has drifted
    /// in between, unless the disagreement is so big that they must be of different things.
    func ties() -> [(Sighting, Sighting)] {
        let usable = sightings[lastMisaim...].filter { $0.t > 0 && $0.spread <= Self.maxTieSpread }
        return zip(usable, usable.dropFirst()).filter { $0.gap($1) <= Self.maxTieGap }
    }

    /// Where to start: a pin moved again right away was badly aimed, not adrift.
    private var lastMisaim: Int {
        sightings.indices.dropFirst().last {
            sightings[$0].restart && sightings[$0].t - sightings[$0 - 1].t < Self.misaimNanos
        } ?? 0
    }

    mutating func undo() {
        if !canUndo { return }
        sightings.removeLast()
        fix = Self.solve(sightings)
    }

    private static func active(_ all: [Sighting]) -> [Sighting] {
        Array(all[(all.lastIndex { $0.onMap || $0.restart } ?? 0)...])
    }

    static func solve(_ all: [Sighting]) -> PinFix { fit(all).fix }

    /// Weighted least squares over each sighting's horizontal position and uncertainty. Height is
    /// ignored on purpose: a trunk or corner is a vertical line, so different sightings may aim at
    /// different heights on it and still cross in the same place. The misfit is how badly the
    /// sightings disagree: about 1 if they fit their stated errors.
    private static func fit(_ all: [Sighting]) -> (fix: PinFix, misfit: Double) {
        let use = active(all)
        var x = use[0].target.x, z = use[0].target.z
        var sigma: Float = 0
        var disagreement = 1.0
        for _ in 0..<4 { // Aiming error depends on the distance to the answer.
            var a = 0.0, b = 0.0, c = 0.0, p = 0.0, q = 0.0
            var info: [(xx: Double, xz: Double, zz: Double, x: Double, z: Double)] = []
            for s in use {
                let dx = Double(s.direction.x), dz = Double(s.direction.z)
                let flat = hypot(s.direction.x, s.direction.z)
                let away = flat > 0.3 ? hypot(x - s.origin.x, z - s.origin.z) / flat : s.range
                let across = Double(s.onMap ? s.rangeSigma : angleSigma * away + minSigma)
                let v = across * across, r = Double(s.rangeSigma * s.rangeSigma) - v
                let xx = v + r * dx * dx, xz = r * dx * dz, zz = v + r * dz * dz
                let det = xx * zz - xz * xz
                let w = (
                    xx: zz / det, xz: -xz / det, zz: xx / det,
                    x: Double(s.origin.x) + Double(s.range) * dx, z: Double(s.origin.z) + Double(s.range) * dz
                )
                a += w.xx; b += w.xz; c += w.zz
                p += w.xx * w.x + w.xz * w.z; q += w.xz * w.x + w.zz * w.z
                info.append(w)
            }
            let det = a * c - b * b
            let nx = (c * p - b * q) / det, nz = (a * q - b * p) / det
            var misfit = 0.0
            for w in info {
                let dx = w.x - nx, dz = w.z - nz
                misfit += w.xx * dx * dx + 2 * w.xz * dx * dz + w.zz * dz * dz
            }
            // Largest axis of the error ellipse, widened if the sightings disagree.
            let spread = 1 / ((a + c) / 2 - sqrt((a - c) * (a - c) / 4 + b * b))
            if use.count > 1 { disagreement = misfit / Double(2 * use.count - 2) }
            sigma = Float(sqrt(spread * max(1, disagreement)))
            x = Float(nx); z = Float(nz)
        }
        return (PinFix(x: x, z: z, sigma: sigma), disagreement)
    }

    static func onMap(_ x: Float, _ y: Float, _ z: Float, t: Int64 = 0) -> Sighting {
        Sighting(origin: SIMD3(x, y + 1, z), direction: SIMD3(0, -1, 0), range: 1, rangeSigma: 0.08, onMap: true, t: t)
    }

    /// A sighting through an image pixel. Uses depth where there is any, the ground plane if the ray
    /// lands on it, and otherwise a guess that only a second angle can settle.
    static func look(_ shot: Shot, _ u: Float, _ v: Float, depth: DepthMap?, hasGround: Bool, t: Int64 = 0) -> Sighting {
        let dir = shot.ray(u, v)
        let length = simd_length(dir)
        let measured = depth?.at(u, v).flatMap { (0.2...12).contains($0) ? $0 : nil }
        let ground = hasGround ? shot.groundDepth(dir).flatMap { $0 * length < 12 ? $0 : nil } : nil
        let d: Float, sigma: Float
        if let ground, measured.map({ abs(ground - $0) < max(0.08, 0.1 * $0) }) ?? true {
            d = ground
            sigma = measured == nil ? 0.15 * ground : 0.03 + 0.01 * ground * ground
        } else if let measured {
            d = measured
            sigma = 0.03 + 0.015 * measured * measured
        } else {
            d = 5
            sigma = 20
        }
        return Sighting(origin: shot.position, direction: dir / length, range: d * length, rangeSigma: sigma * length, t: t)
    }
}

// MARK: - Files

extension Pin: Encodable {
    private struct SightingRecord: Encodable {
        var origin: [Float], direction: [Float], range: Float, range_sigma: Float, on_map: Bool, t_ns: Int64, restart: Bool
    }

    private enum Key: String, CodingKey { case id, type, tags, x, z, sigma_m, sightings }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(id, forKey: .id)
        try c.encode(type.label, forKey: .type)
        try c.encode(type.tags, forKey: .tags)
        try c.encode(fix.x, forKey: .x)
        try c.encode(fix.z, forKey: .z)
        try c.encode(fix.sigma, forKey: .sigma_m)
        try c.encode(sightings.map { s in
            SightingRecord(
                origin: [s.origin.x, s.origin.y, s.origin.z], direction: [s.direction.x, s.direction.y, s.direction.z],
                range: s.range, range_sigma: s.rangeSigma, on_map: s.onMap, t_ns: s.t, restart: s.restart
            )
        }, forKey: .sightings)
    }
}

/// The exported pins, as GeoJSON that JOSM and iD can load.
struct PinFile: Codable {
    struct Feature: Codable {
        var type = "Feature"
        var properties: [String: Value]
        var geometry: Point
    }

    struct Point: Codable {
        var type = "Point"
        /// Longitude, latitude.
        var coordinates: [Double]
    }

    enum Value: Codable, Equatable {
        case text(String), number(Double)

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let n = try? c.decode(Double.self) { self = .number(n) } else { self = .text(try c.decode(String.self)) }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .text(let s): try c.encode(s)
            case .number(let n): try c.encode(n)
            }
        }
    }

    var type = "FeatureCollection"
    var features: [Feature]

    init(_ pins: [Pin], _ a: Alignment) {
        features = pins.map { pin in
            let x = Double(pin.fix.x), z = Double(pin.fix.z)
            var properties = pin.type.tags.mapValues { Value.text($0) }
            properties["name"] = .text(pin.name)
            properties["orthowalk:type"] = .text(pin.type.label)
            properties["orthowalk:sightings"] = .number(Double(pin.views))
            properties["orthowalk:error_m"] = .number((Double(pin.fix.sigma) * 100).rounded() / 100)
            return Feature(properties: properties, geometry: Point(coordinates: [a.lon(x, z), a.lat(x, z)]))
        }
    }

    func write(to url: URL) throws { try SavedMap.encoder.encode(self).write(to: url, options: .atomic) }
}
