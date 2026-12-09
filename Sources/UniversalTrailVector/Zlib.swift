import CZlib
import Foundation

/// zlib streams (RFC 1950) for map tiles (SPEC.md 5.5).
enum Zlib {
    /// Compresses at level 9, like the prototype (`zlib.compress(data, 9)`).
    static func compress(_ bytes: [UInt8], level: Int32 = 9) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: czlib_compress_bound(bytes.count))
        var length = out.count
        let status = out.withUnsafeMutableBufferPointer { dst in
            bytes.withUnsafeBufferPointer { src in
                czlib_compress(dst.baseAddress, &length, src.baseAddress, src.count, level)
            }
        }
        precondition(status == 0, "zlib compress2 failed with status \(status)")
        out.removeSubrange(length...)
        return out
    }

    /// Decompresses one zlib stream that must give exactly `rawLength` bytes
    /// and use all of `stream`.
    static func decompress(_ stream: UnsafeRawBufferPointer, rawLength: Int) throws -> [UInt8] {
        // One spare byte shows a stream that is longer than raw_length.
        var out = [UInt8](repeating: 0, count: rawLength + 1)
        var produced = out.count
        var consumed = stream.count
        let status = out.withUnsafeMutableBufferPointer { dst in
            czlib_uncompress(dst.baseAddress, &produced, stream.baseAddress?.assumingMemoryBound(to: UInt8.self),
                             &consumed)
        }
        guard status == 0, produced == rawLength, consumed == stream.count else {
            throw TVRError("zlib stream does not give raw_length bytes")
        }
        out.removeLast()
        return out
    }
}
