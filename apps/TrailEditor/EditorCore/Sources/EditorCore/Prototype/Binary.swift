import Foundation

/// CRC-32 (IEEE 802.3, as zlib and PNG).
enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum<C: Collection>(_ bytes: C, initial: UInt32 = 0) -> UInt32 where C.Element == UInt8 {
        var c = ~initial
        for b in bytes { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return ~c
    }
}

/// Little-endian byte buffer for writing.
struct ByteWriter {
    var bytes: [UInt8] = []

    var count: Int { bytes.count }

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func i8(_ v: Int8) { bytes.append(UInt8(bitPattern: v)) }
    mutating func u16(_ v: UInt16) { bytes.append(UInt8(v & 0xFF)); bytes.append(UInt8(v >> 8)) }
    mutating func u32(_ v: UInt32) { for s in stride(from: 0, to: 32, by: 8) { bytes.append(UInt8((v >> UInt32(s)) & 0xFF)) } }
    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func u64(_ v: UInt64) { for s in stride(from: 0, to: 64, by: 8) { bytes.append(UInt8((v >> UInt64(s)) & 0xFF)) } }
    mutating func append(_ other: [UInt8]) { bytes += other }
    mutating func pad(to alignment: Int) { while bytes.count % alignment != 0 { bytes.append(0) } }

    mutating func varint(_ v: UInt32) {
        var u = v
        while u >= 0x80 {
            bytes.append(UInt8(u & 0x7F) | 0x80)
            u >>= 7
        }
        bytes.append(UInt8(u))
    }

    mutating func zigzag(_ n: Int32) {
        varint(UInt32(bitPattern: (n << 1) ^ (n >> 31)))
    }

    mutating func set(u32 v: UInt32, at offset: Int) {
        for k in 0..<4 { bytes[offset + k] = UInt8((v >> UInt32(8 * k)) & 0xFF) }
    }
}

/// Little-endian reads with bounds checks.
struct ByteReader {
    let bytes: [UInt8]

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    func check(_ offset: Int, _ size: Int) throws {
        guard offset >= 0, size >= 0, offset <= bytes.count - size else {
            throw TrailFileError("Datei ist beschädigt (Lesen außerhalb der Datei bei Byte \(offset)).")
        }
    }

    func u8(_ o: Int) throws -> UInt8 { try check(o, 1); return bytes[o] }
    func i8(_ o: Int) throws -> Int8 { Int8(bitPattern: try u8(o)) }
    func u16(_ o: Int) throws -> UInt16 {
        try check(o, 2)
        return UInt16(bytes[o]) | UInt16(bytes[o + 1]) << 8
    }
    func u32(_ o: Int) throws -> UInt32 {
        try check(o, 4)
        var v: UInt32 = 0
        for k in 0..<4 { v |= UInt32(bytes[o + k]) << UInt32(8 * k) }
        return v
    }
    func i32(_ o: Int) throws -> Int32 { Int32(bitPattern: try u32(o)) }
    func u64(_ o: Int) throws -> UInt64 {
        try check(o, 8)
        var v: UInt64 = 0
        for k in 0..<8 { v |= UInt64(bytes[o + k]) << UInt64(8 * k) }
        return v
    }
    func slice(_ o: Int, _ n: Int) throws -> ArraySlice<UInt8> {
        try check(o, n)
        return bytes[o..<(o + n)]
    }

    /// Reads an unsigned LEB128 varint of at most 5 bytes (SPEC.md 5.1).
    func varint(_ pos: inout Int, end: Int) throws -> UInt32 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        for _ in 0..<5 {
            guard pos < end else { throw TrailFileError("Geometrie endet mitten in einer Zahl.") }
            let b = bytes[pos]
            pos += 1
            result |= UInt64(b & 0x7F) << shift
            if b < 0x80 { return UInt32(truncatingIfNeeded: result) }
            shift += 7
        }
        throw TrailFileError("Zahl in der Geometrie ist länger als 5 Bytes.")
    }

    func zigzag(_ pos: inout Int, end: Int) throws -> Int32 {
        let u = try varint(&pos, end: end)
        return Int32(bitPattern: (u >> 1) ^ (0 &- (u & 1)))
    }
}

enum FourCC {
    static func code(_ s: String) -> [UInt8] { Array(s.utf8) }
    static func name(_ b: ArraySlice<UInt8>) -> String { String(decoding: b, as: UTF8.self) }
}
