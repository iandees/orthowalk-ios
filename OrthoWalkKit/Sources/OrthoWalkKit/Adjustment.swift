import Foundation

/// How the map was moved by hand to match imagery: turned (degrees clockwise) and resized about a
/// centre, then shifted by `dx`, `dy`. The shift and the centre are in web-mercator metres.
struct Adjustment: Codable, Equatable {
    var dx = 0.0, dy = 0.0, turn = 0.0, scale = 1.0

    func move(_ x: Double, _ y: Double, _ cx: Double, _ cy: Double) -> (x: Double, y: Double) {
        let a = -radians(turn)
        let c = scale * cos(a), s = scale * sin(a)
        return (cx + dx + c * (x - cx) - s * (y - cy), cy + dy + s * (x - cx) + c * (y - cy))
    }

    /// The alignment that puts the mosaic where it was dragged to.
    func apply(_ a: Alignment, _ cx: Double, _ cy: Double) -> Alignment {
        let p = move(Mercator.x(a.lon(0, 0)), Mercator.y(a.lat(0, 0)), cx, cy)
        var out = a
        out.yaw -= radians(turn)
        out.scale *= scale
        out.te = a.frame.east(Mercator.lon(p.x))
        out.tn = a.frame.north(Mercator.lat(p.y))
        return out
    }

    func apply(_ pins: PinFile, _ cx: Double, _ cy: Double) -> PinFile {
        var out = pins
        for i in out.features.indices {
            let c = out.features[i].geometry.coordinates
            let p = move(Mercator.x(c[0]), Mercator.y(c[1]), cx, cy)
            out.features[i].geometry.coordinates = [Mercator.lon(p.x), Mercator.lat(p.y)]
        }
        return out
    }
}

/// A finished capture on disk: where GPS put it, and which tiles were exported.
struct SavedMap {
    var dir: URL
    var alignment: Alignment
    var tiles: URL

    private struct File: Codable {
        var lat0: Double, lon0: Double, yaw: Double, te: Double, tn: Double
        var fixes: Int
        var rms_m: Double
        var compass: Bool?
        var tiles_in: String
    }

    var name: String { dir.lastPathComponent }
    var pinsFile: URL { dir.appending(path: "orthowalk-\(name)-pins.geojson") }
    private var adjustmentFile: URL { dir.appending(path: "adjustment.json") }

    init(dir: URL, alignment: Alignment, tiles: URL) {
        self.dir = dir
        self.alignment = alignment
        self.tiles = tiles
    }

    init(reading dir: URL) throws {
        let f = try JSONDecoder().decode(File.self, from: Data(contentsOf: dir.appending(path: "alignment.json")))
        self.dir = dir
        alignment = Alignment(frame: LocalFrame(f.lat0, f.lon0), yaw: f.yaw, te: f.te, tn: f.tn, fixes: f.fixes, rmsMeters: f.rms_m)
        tiles = f.tiles_in == "." ? dir : dir.appending(path: f.tiles_in)
    }

    func write(compass: Bool) throws {
        let f = File(
            lat0: alignment.frame.lat0, lon0: alignment.frame.lon0, yaw: alignment.yaw, te: alignment.te, tn: alignment.tn,
            fixes: alignment.fixes, rms_m: alignment.rmsMeters, compass: compass,
            tiles_in: tiles.lastPathComponent == name ? "." : tiles.lastPathComponent
        )
        try Self.encoder.encode(f).write(to: dir.appending(path: "alignment.json"), options: .atomic)
    }

    func pins() throws -> PinFile? {
        guard FileManager.default.fileExists(atPath: pinsFile.path) else { return nil }
        return try JSONDecoder().decode(PinFile.self, from: Data(contentsOf: pinsFile))
    }

    func save(_ a: Adjustment) throws { try Self.encoder.encode(a).write(to: adjustmentFile, options: .atomic) }

    /// What was saved last time, so that lining up again starts from there.
    func adjustment() -> Adjustment {
        (try? JSONDecoder().decode(Adjustment.self, from: Data(contentsOf: adjustmentFile))) ?? Adjustment()
    }

    /// The newest capture in `captures` that has a map. Capture folders are named by their start time.
    static func latest(in captures: URL) -> URL? {
        let all = (try? FileManager.default.contentsOfDirectory(at: captures, includingPropertiesForKeys: nil)) ?? []
        return all.filter { FileManager.default.fileExists(atPath: $0.appending(path: "alignment.json").path) }
            .max { $0.lastPathComponent < $1.lastPathComponent }
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }()
}
