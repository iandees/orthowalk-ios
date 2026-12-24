import CoreGraphics
import Foundation

/// A small north-up picture of a finished mosaic, with its edges in metres east and north before the
/// alignment's scale and shift.
struct Preview {
    var image: CGImage
    var west: Double, south: Double, east: Double, north: Double

    init?(_ store: CaptureStore, _ a: Alignment, pixels: Int = 1000) {
        let step = 4, n = TileKey.px / step, size = Double(TileKey.meters)
        let c = cos(a.yaw), s = sin(a.yaw), space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        var west = Double.infinity, east = -Double.infinity, south = Double.infinity, north = -Double.infinity
        var tiles: [(key: TileKey, image: CGImage)] = []
        for key in store.tileKeys().prefix(400) {
            guard let data = store.loadTile(key) else { continue }
            var small = [UInt8](repeating: 0, count: n * n * 4)
            for row in 0..<n {
                for col in 0..<n {
                    let from = (row * step * TileKey.px + col * step) * 4, to = (row * n + col) * 4
                    if data[from + 3] == 0 { continue }
                    let x = (Double(key.i) + Double(col) / Double(n)) * size, z = (Double(key.j) + Double(row) / Double(n)) * size
                    let e = c * x + s * z, no = s * x - c * z
                    west = min(west, e); east = max(east, e); south = min(south, no); north = max(north, no)
                    for ch in 0..<3 { small[to + ch] = data[from + ch] }
                    small[to + 3] = 255
                }
            }
            if let provider = CGDataProvider(data: Data(small) as CFData), let image = CGImage(
                width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
            ) { tiles.append((key, image)) }
        }
        guard east > west, north > south else { return nil }
        let k = Double(pixels) / max(east - west, north - south)
        let w = max(Int((east - west) * k), 1), h = max(Int((north - south) * k), 1)
        guard let g = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
        else { return nil }
        // From here on draw in AR (x, z), with the page's own y pointing up, which is north.
        g.concatenate(CGAffineTransform(a: c * k, b: s * k, c: s * k, d: -c * k, tx: -west * k, ty: -south * k))
        for (key, image) in tiles {
            g.saveGState()
            // Images draw bottom up, but row 0 of a tile is at its lowest z.
            g.translateBy(x: Double(key.i) * size, y: Double(key.j + 1) * size)
            g.scaleBy(x: 1, y: -1)
            g.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            g.restoreGState()
        }
        guard let image = g.makeImage() else { return nil }
        self.image = image
        (self.west, self.south, self.east, self.north) = (west, south, east, north)
    }
}
