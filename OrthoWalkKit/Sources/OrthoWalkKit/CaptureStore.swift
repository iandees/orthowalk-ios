import CoreImage
import Foundation
import ImageIO
import simd

/// One line of frames.jsonl. The Android app writes the same format.
struct FrameRecord: Codable {
    struct Depth: Codable {
        var file: String, width: Int, height: Int
        var image_u: [Float], image_v: [Float]
    }

    var file: String
    var t_ns: Int64
    var position: [Float]
    var quaternion_xyzw: [Float]
    var fx: Float, fy: Float, cx: Float, cy: Float
    var ground_abc: [Float]
    var depth: Depth?
}

struct GpsRecord: Codable {
    var t_ns: Int64
    var lat: Double, lon: Double, alt: Double, accuracy: Double
    var ar_x: Double, ar_z: Double
    /// Left out while there is none.
    var compass_yaw: Double?
}

/// One capture session on disk: mosaic tiles, plus the source frames with poses and GPS log so the
/// mosaic can be rebuilt with better processing later. Writes happen on a background queue.
final class CaptureStore: @unchecked Sendable {
    let dir: URL
    private let io = DispatchQueue(label: "com.mapki.orthowalk.store", qos: .utility)
    private let lock = NSLock()
    private var pendingTiles: [TileKey: (id: Int, data: [UInt8])] = [:]
    private var saves = 0
    private var pendingFrames = 0
    private var frameCount = 0
    private var failure: String?
    private var closed = false
    private let images = CIContext()

    private var tileDir: URL { dir.appending(path: "tiles") }

    init(_ dir: URL) throws {
        self.dir = dir
        for sub in ["tiles", "frames"] {
            try FileManager.default.createDirectory(at: dir.appending(path: sub), withIntermediateDirectories: true)
        }
    }

    var error: String? { lock.withLock { failure } }

    /// ARKit has few camera buffers, so only a couple may wait to be written.
    var busy: Bool { lock.withLock { pendingFrames >= 2 } }

    private func submit(_ work: @escaping () throws -> Void) {
        if lock.withLock({ closed }) { return } // A late GPS fix; the session is already complete.
        io.async { [self] in
            do { try work() } catch { lock.withLock { failure = error.localizedDescription } }
        }
    }

    private func tileFile(_ k: TileKey) -> URL { tileDir.appending(path: "\(k.i)_\(k.j).rgba.gz") }

    func saveTile(_ key: TileKey, _ data: [UInt8]) {
        let id = lock.withLock {
            saves += 1
            pendingTiles[key] = (saves, data)
            return saves
        }
        submit { [self] in
            try Zip.deflate(data, gzip: true).write(to: tileFile(key), options: .atomic)
            lock.withLock { if pendingTiles[key]?.id == id { pendingTiles[key] = nil } }
        }
    }

    func loadTile(_ key: TileKey) -> [UInt8]? {
        if let waiting = lock.withLock({ pendingTiles[key]?.data }) { return waiting }
        guard let packed = try? Data(contentsOf: tileFile(key)) else { return nil }
        return try? Zip.gunzip(packed, size: TileKey.bytes)
    }

    /// Tiles on disk. Call ``close()`` first so none are missing.
    func tileKeys() -> Set<TileKey> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tileDir.path)) ?? []
        return Set(names.compactMap { name in
            let parts = name.prefix { $0 != "." }.split(separator: "_").compactMap { Int($0) }
            return parts.count == 2 ? TileKey(i: parts[0], j: parts[1]) : nil
        })
    }

    func saveFrame(_ image: CVPixelBuffer, _ shot: Shot, t: Int64, depth: DepthMap?) {
        let name = String(format: "%06d", frameCount)
        frameCount += 1
        let q = simd_quatf(shot.rotation.transpose).vector
        var record = FrameRecord(
            file: "frames/\(name).jpg", t_ns: t, position: [shot.position.x, shot.position.y, shot.position.z],
            quaternion_xyzw: [q.x, q.y, q.z, q.w], fx: shot.fx, fy: shot.fy, cx: shot.cx, cy: shot.cy,
            ground_abc: [shot.ground.a, shot.ground.b, shot.ground.c]
        )
        if let depth {
            record.depth = .init(
                file: "frames/\(name).depth16.gz", width: depth.width, height: depth.height,
                image_u: [depth.imageU.x, depth.imageU.y, depth.imageU.z], image_v: [depth.imageV.x, depth.imageV.y, depth.imageV.z]
            )
        }
        lock.withLock { pendingFrames += 1 }
        submit { [self] in
            defer { lock.withLock { pendingFrames -= 1 } }
            let quality = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.88]
            try images.writeJPEGRepresentation(
                of: CIImage(cvPixelBuffer: image), to: dir.appending(path: record.file),
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: quality
            )
            if let depth, let file = record.depth?.file {
                let raw = depth.mm.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] }
                try Zip.deflate(raw, gzip: true).write(to: dir.appending(path: file))
            }
            try append("frames.jsonl", record)
        }
    }

    func log(_ file: String, _ record: some Encodable) {
        submit { [self] in try append(file, record) }
    }

    private func append(_ file: String, _ record: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let line = try encoder.encode(record) + Data("\n".utf8)
        let url = dir.appending(path: file)
        guard FileManager.default.fileExists(atPath: url.path) else { return try line.write(to: url) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    func savePins(_ pins: [Pin]) {
        submit { [self] in try SavedMap.encoder.encode(pins).write(to: dir.appending(path: "pins.json"), options: .atomic) }
    }

    /// Finishes all queued writes and accepts no more.
    func close() throws {
        lock.withLock { closed = true }
        io.sync {}
        if let error { throw Failure("Some data could not be written: \(error)") }
    }
}

/// A photo saved by ``CaptureStore``, read back with its pose.
struct SavedFrame {
    var file: URL
    var t: Int64
    var shot: Shot
    private var dir: URL
    private var depth: FrameRecord.Depth?

    static func readAll(_ dir: URL) throws -> [SavedFrame] {
        guard let text = try? String(contentsOf: dir.appending(path: "frames.jsonl"), encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").map {
            try SavedFrame(JSONDecoder().decode(FrameRecord.self, from: Data($0.utf8)), dir)
        }
    }

    private init(_ r: FrameRecord, _ dir: URL) throws {
        self.dir = dir
        file = dir.appending(path: r.file)
        t = r.t_ns
        depth = r.depth
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int
        else { throw Failure("Could not read \(r.file)") }
        let q = simd_quatf(vector: SIMD4(r.quaternion_xyzw))
        shot = Shot(
            rotation: simd_float3x3(q).transpose, position: SIMD3(r.position), fx: r.fx, fy: r.fy, cx: r.cx, cy: r.cy,
            width: Float(width), height: Float(height), ground: Plane(a: r.ground_abc[0], b: r.ground_abc[1], c: r.ground_abc[2])
        )
    }

    func readDepth() throws -> DepthMap? {
        guard let d = depth else { return nil }
        let count = d.width * d.height
        let raw = try Zip.gunzip(Data(contentsOf: dir.appending(path: d.file)), size: count * 2)
        return DepthMap(
            width: d.width, height: d.height, mm: (0..<count).map { UInt16(raw[2 * $0]) | UInt16(raw[2 * $0 + 1]) << 8 },
            imageU: SIMD3(d.image_u), imageV: SIMD3(d.image_v)
        )
    }
}
