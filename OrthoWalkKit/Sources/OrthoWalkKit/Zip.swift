import Foundation
import zlib

enum Zip {
    /// Compresses in the zlib format that TIFF uses, or as a .gz file.
    static func deflate(_ data: [UInt8], gzip: Bool) throws -> Data {
        var s = z_stream()
        guard deflateInit2_(&s, 6, Z_DEFLATED, gzip ? 31 : 15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw Failure("Could not compress") }
        defer { deflateEnd(&s) }
        var out = Data(count: Int(deflateBound(&s, UInt(data.count))))
        let result = data.withUnsafeBufferPointer { from in
            out.withUnsafeMutableBytes { to in
                s.next_in = UnsafeMutablePointer(mutating: from.baseAddress)
                s.avail_in = UInt32(from.count)
                s.next_out = to.bindMemory(to: UInt8.self).baseAddress
                s.avail_out = UInt32(to.count)
                return zlib.deflate(&s, Z_FINISH)
            }
        }
        guard result == Z_STREAM_END else { throw Failure("Could not compress") }
        out.count = Int(s.total_out)
        return out
    }

    /// Reads .gz data that is `size` bytes once unpacked.
    static func gunzip(_ data: Data, size: Int) throws -> [UInt8] {
        var s = z_stream()
        guard inflateInit2_(&s, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Failure("Could not decompress") }
        defer { inflateEnd(&s) }
        var out = [UInt8](repeating: 0, count: size)
        let result = data.withUnsafeBytes { from in
            out.withUnsafeMutableBufferPointer { to in
                s.next_in = UnsafeMutablePointer(mutating: from.bindMemory(to: UInt8.self).baseAddress)
                s.avail_in = UInt32(from.count)
                s.next_out = to.baseAddress
                s.avail_out = UInt32(to.count)
                return zlib.inflate(&s, Z_FINISH)
            }
        }
        guard result == Z_STREAM_END, Int(s.total_out) == size else { throw Failure("A saved file is damaged") }
        return out
    }
}
