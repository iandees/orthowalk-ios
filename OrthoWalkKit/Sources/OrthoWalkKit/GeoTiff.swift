import Foundation

/// Tiled, deflate-compressed RGBA GeoTIFF in EPSG:3857.
final class GeoTiffWriter {
    static let tile = 256

    private let width: Int, height: Int
    private let west: Double, north: Double, pixelSize: Double
    private let cols: Int
    private let out: FileHandle
    private var position = 0
    private var offsets: [Int], sizes: [Int]
    private var empty = (offset: 0, size: 0)

    init(_ file: URL, width: Int, height: Int, west: Double, north: Double, pixelSize: Double) throws {
        self.width = width
        self.height = height
        self.west = west
        self.north = north
        self.pixelSize = pixelSize
        cols = (width + Self.tile - 1) / Self.tile
        let count = cols * ((height + Self.tile - 1) / Self.tile)
        offsets = Array(repeating: 0, count: count)
        sizes = offsets
        try Data().write(to: file)
        out = try FileHandle(forWritingTo: file)
        try append(Data(count: 8))
        empty = try appendTile([UInt8](repeating: 0, count: Self.tile * Self.tile * 4))
    }

    func writeTile(_ col: Int, _ row: Int, _ rgba: [UInt8]) throws {
        let i = row * cols + col
        (offsets[i], sizes[i]) = try appendTile(rgba)
    }

    private func append(_ data: Data) throws {
        guard position + data.count < 0xFFFF_0000 else { throw Failure("The map is too large for a TIFF") }
        try out.write(contentsOf: data)
        position += data.count
    }

    private func appendTile(_ rgba: [UInt8]) throws -> (offset: Int, size: Int) {
        let packed = try Zip.deflate(rgba, gzip: false)
        let at = position
        try append(packed)
        return (at, packed.count)
    }

    func finish() throws {
        // Empty tiles all share one blob, which readers without sparse-TIFF support can handle.
        for i in offsets.indices where sizes[i] == 0 { (offsets[i], sizes[i]) = empty }
        if position % 2 == 1 { try append(Data(count: 1)) }

        var entries: [(tag: Int, type: Int, count: Int, data: Data)] = []
        func shorts(_ tag: Int, _ v: Int...) { entries.append((tag, 3, v.count, v.reduce(into: Data()) { $0.put(UInt16($1)) })) }
        func ints(_ tag: Int, _ v: [Int]) { entries.append((tag, 4, v.count, v.reduce(into: Data()) { $0.put(UInt32($1)) })) }
        func doubles(_ tag: Int, _ v: Double...) { entries.append((tag, 12, v.count, v.reduce(into: Data()) { $0.put($1.bitPattern) })) }
        ints(256, [width])
        ints(257, [height])
        shorts(258, 8, 8, 8, 8)
        shorts(259, 8) // Adobe deflate
        shorts(262, 2) // RGB
        shorts(277, 4)
        shorts(284, 1)
        shorts(322, Self.tile)
        shorts(323, Self.tile)
        ints(324, offsets)
        ints(325, sizes)
        shorts(338, 2) // unassociated alpha
        doubles(33550, pixelSize, pixelSize, 0)
        doubles(33922, 0, 0, 0, west, north, 0)
        shorts(34735, 1, 1, 0, 3, 1024, 0, 1, 1, 1025, 0, 1, 1, 3072, 0, 1, 3857)

        let directory = position
        var head = Data(), extras = Data()
        let extraStart = directory + 2 + entries.count * 12 + 4
        head.put(UInt16(entries.count))
        for e in entries {
            head.put(UInt16(e.tag)); head.put(UInt16(e.type)); head.put(UInt32(e.count))
            if e.data.count <= 4 {
                head.append(e.data)
                head.append(Data(count: 4 - e.data.count))
            } else {
                head.put(UInt32(extraStart + extras.count))
                extras.append(e.data)
            }
        }
        head.put(UInt32(0))
        try append(head + extras)
        try out.seek(toOffset: 0)
        var header = Data("II".utf8)
        header.put(UInt16(42)); header.put(UInt32(directory))
        try out.write(contentsOf: header)
        try out.close()
    }
}

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
}

/// Resamples the AR-aligned mosaic tiles into a north-up web-mercator GeoTIFF.
enum GeoTiffExporter {
    /// `load` returns ``TileKey/px``² RGBA pixels (alpha 0 = no data), row 0 at the tile's minimum z.
    static func export(
        _ keys: Set<TileKey>, load: @escaping (TileKey) -> [UInt8]?, align: Alignment, to file: URL, progress: (Int) -> Void = { _ in }
    ) throws {
        if keys.isEmpty { throw Failure("Nothing was captured") }
        let size = Double(TileKey.meters)
        var west = Double.infinity, east = -Double.infinity, south = Double.infinity, north = -Double.infinity
        for k in keys {
            for (cx, cz) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                let x = Double(k.i + cx) * size, z = Double(k.j + cz) * size
                let mx = Mercator.x(align.lon(x, z)), my = Mercator.y(align.lat(x, z))
                west = min(west, mx); east = max(east, mx)
                south = min(south, my); north = max(north, my)
            }
        }
        let res = size / Double(TileKey.px) / cos(radians(align.frame.lat0))
        let w = Int(((east - west) / res).rounded(.up)), h = Int(((north - south) / res).rounded(.up))
        let t = GeoTiffWriter.tile
        let source = TileCache(keys, load)
        let out = try GeoTiffWriter(file, width: w, height: h, west: west, north: north, pixelSize: res)
        let rows = (h + t - 1) / t
        for row in 0..<rows {
            for col in 0..<(w + t - 1) / t {
                let eastings = (0..<t).map { align.frame.east(Mercator.lon(west + (Double(col * t + $0) + 0.5) * res)) }
                let nTop = align.frame.north(Mercator.lat(north - Double(row * t) * res))
                let nBottom = align.frame.north(Mercator.lat(north - Double((row + 1) * t) * res))
                if !touches(keys, align, eastings[0], eastings[t - 1], nBottom, nTop) { continue }
                var rgba = [UInt8](repeating: 0, count: t * t * 4)
                var any = false
                for py in 0..<t {
                    let n = align.frame.north(Mercator.lat(north - (Double(row * t + py) + 0.5) * res))
                    // The way across a row is a straight line in the AR world.
                    let u0 = align.arX(eastings[0], n), v0 = align.arZ(eastings[0], n)
                    let u1 = align.arX(eastings[t - 1], n), v1 = align.arZ(eastings[t - 1], n)
                    for px in 0..<t {
                        let f = Double(px) / Double(t - 1)
                        let u = (u0 + (u1 - u0) * f) / size * Double(TileKey.px) - 0.5
                        let v = (v0 + (v1 - v0) * f) / size * Double(TileKey.px) - 0.5
                        guard let c = source.sample(u, v) else { continue }
                        let o = (py * t + px) * 4
                        for ch in 0..<3 { rgba[o + ch] = UInt8(min(c[ch] + 0.5, 255)) }
                        rgba[o + 3] = 255
                        any = true
                    }
                }
                if any { try out.writeTile(col, row, rgba) }
            }
            progress(100 * (row + 1) / rows)
        }
        try out.finish()
    }

    private static func touches(_ keys: Set<TileKey>, _ a: Alignment, _ e0: Double, _ e1: Double, _ n0: Double, _ n1: Double) -> Bool {
        let corners = [(e0, n0), (e1, n0), (e0, n1), (e1, n1)]
        let xs = corners.map { a.arX($0.0, $0.1) }, zs = corners.map { a.arZ($0.0, $0.1) }
        let pad = 0.05
        for i in TileKey.index(xs.min()! - pad)...TileKey.index(xs.max()! + pad) {
            for j in TileKey.index(zs.min()! - pad)...TileKey.index(zs.max()! + pad) where keys.contains(TileKey(i: i, j: j)) {
                return true
            }
        }
        return false
    }
}

/// Reads mosaic pixels, keeping recently used tiles in memory.
private final class TileCache {
    private let keys: Set<TileKey>
    private let load: (TileKey) -> [UInt8]?
    private var cache: [TileKey: [UInt8]?] = [:]
    private var order: [TileKey] = []
    private var current: (key: TileKey, data: [UInt8]?)?

    init(_ keys: Set<TileKey>, _ load: @escaping (TileKey) -> [UInt8]?) {
        self.keys = keys
        self.load = load
    }

    private func select(_ k: TileKey) {
        if current?.key == k { return }
        guard keys.contains(k) else { current = (k, nil); return }
        if let hit = cache[k] {
            order.removeAll { $0 == k }
            order.append(k)
            current = (k, hit)
            return
        }
        let data = load(k)
        cache[k] = .some(data)
        order.append(k)
        if order.count > 32 { cache[order.removeFirst()] = nil }
        current = (k, data)
    }

    private func pixel(_ x: Int, _ y: Int) -> SIMD4<Float>? {
        let n = TileKey.px
        select(TileKey(i: x >> 9, j: y >> 9)) // 512 = 1 << 9, rounding down for negatives too
        guard let current, let data = current.data else { return nil }
        let o = ((y & (n - 1)) * n + (x & (n - 1))) * 4
        return data[o + 3] == 0 ? nil : SIMD4(Float(data[o]), Float(data[o + 1]), Float(data[o + 2]), 1)
    }

    /// Bilinear over covered pixels only; the nearest pixel must be covered so edges don't grow.
    func sample(_ u: Double, _ v: Double) -> SIMD4<Float>? {
        let u0 = u.rounded(.down), v0 = v.rounded(.down)
        let fu = Float(u - u0), fv = Float(v - v0)
        let x = Int(u0), y = Int(v0)
        guard pixel(x + (fu >= 0.5 ? 1 : 0), y + (fv >= 0.5 ? 1 : 0)) != nil else { return nil }
        var sum = SIMD4<Float>.zero
        if let p = pixel(x, y) { sum += (1 - fu) * (1 - fv) * p }
        if let p = pixel(x + 1, y) { sum += fu * (1 - fv) * p }
        if let p = pixel(x, y + 1) { sum += (1 - fu) * fv * p }
        if let p = pixel(x + 1, y + 1) { sum += fu * fv * p }
        return sum / sum.w
    }
}
