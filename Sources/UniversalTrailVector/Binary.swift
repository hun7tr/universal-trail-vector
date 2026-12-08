import Foundation

// MARK: - Little-endian reading

/// Bounds-checked little-endian reads from raw bytes.
struct ByteReader {
    let buf: UnsafeRawBufferPointer

    @inline(__always) func u8(_ o: Int) -> UInt8 { buf[o] }

    @inline(__always) func u16(_ o: Int) -> UInt16 {
        UInt16(buf[o]) | UInt16(buf[o + 1]) << 8
    }

    @inline(__always) func u32(_ o: Int) -> UInt32 {
        UInt32(buf[o]) | UInt32(buf[o + 1]) << 8 | UInt32(buf[o + 2]) << 16 | UInt32(buf[o + 3]) << 24
    }

    @inline(__always) func i32(_ o: Int) -> Int32 { Int32(bitPattern: u32(o)) }

    @inline(__always) func i8(_ o: Int) -> Int8 { Int8(bitPattern: buf[o]) }

    @inline(__always) func u64(_ o: Int) -> UInt64 { UInt64(u32(o)) | UInt64(u32(o + 4)) << 32 }

    func bbox(_ o: Int) -> BBox {
        BBox(minX: i32(o), minY: i32(o + 4), maxX: i32(o + 8), maxY: i32(o + 12))
    }

    func slice(_ range: Range<Int>) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(rebasing: buf[range])
    }
}

// MARK: - Little-endian writing

struct ByteWriter {
    var bytes: [UInt8] = []

    mutating func u16(_ v: UInt16) {
        bytes.append(UInt8(v & 0xFF))
        bytes.append(UInt8(v >> 8))
    }

    mutating func u32(_ v: UInt32) {
        for s in stride(from: 0, to: 32, by: 8) { bytes.append(UInt8(v >> UInt32(s) & 0xFF)) }
    }

    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }

    mutating func i8(_ v: Int8) { bytes.append(UInt8(bitPattern: v)) }

    mutating func u64(_ v: UInt64) {
        u32(UInt32(truncatingIfNeeded: v))
        u32(UInt32(truncatingIfNeeded: v >> 32))
    }

    mutating func bbox(_ b: BBox) {
        i32(b.minX)
        i32(b.minY)
        i32(b.maxX)
        i32(b.maxY)
    }

    mutating func append<C: Collection>(_ c: C) where C.Element == UInt8 { bytes.append(contentsOf: c) }
}

// MARK: - CRC32 (IEEE 802.3, as in zlib and PNG)

enum CRC32 {
    static let table: [UInt32] = (0 ..< 256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0 ..< 8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    /// CRC32 of `buf`, continuing from a previous result `crc` (0 to start).
    static func checksum(_ buf: UnsafeRawBufferPointer, continuing crc: UInt32 = 0) -> UInt32 {
        var c = ~crc
        table.withUnsafeBufferPointer { t in
            for b in buf { c = t[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return ~c
    }

    static func checksum(_ bytes: [UInt8], continuing crc: UInt32 = 0) -> UInt32 {
        bytes.withUnsafeBytes { checksum($0, continuing: crc) }
    }
}

// MARK: - Varints and zigzag (SPEC.md 5.1)

@inline(__always) func zigzagEncode(_ n: Int32) -> UInt32 {
    UInt32(bitPattern: (n << 1) ^ (n >> 31))
}

@inline(__always) func zigzagDecode(_ u: UInt32) -> Int32 {
    Int32(bitPattern: u >> 1) ^ -Int32(bitPattern: u & 1)
}

@inline(__always) func appendVarint(_ out: inout [UInt8], _ value: UInt32) {
    var v = value
    while v >= 0x80 {
        out.append(UInt8(v & 0x7F) | 0x80)
        v >>= 7
    }
    out.append(UInt8(v))
}

/// Reads an unsigned varint of at most 5 bytes that fits into 32 bits.
@inline(__always) func readVarint(_ buf: UnsafeRawBufferPointer, _ pos: inout Int, end: Int) throws -> UInt32 {
    var result: UInt32 = 0
    var shift: UInt32 = 0
    for i in 0 ..< 5 {
        guard pos < end else { throw TVRError("chunk payload ends inside a varint") }
        let b = buf[pos]
        pos += 1
        if i == 4 && b > 0x0F { throw TVRError("varint longer than 32 bits") }
        result |= UInt32(b & 0x7F) << shift
        if b < 0x80 { return result }
        shift += 7
    }
    throw TVRError("varint longer than 5 bytes")
}

// MARK: - Deterministic ids

/// FNV-1a over the bytes, then the SplitMix64 finalizer (same as the prototype).
struct StableIDHasher {
    private var h: UInt64 = 0xCBF2_9CE4_8422_2325

    mutating func update<C: Sequence>(_ bytes: C) where C.Element == UInt8 {
        for b in bytes { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01B3 }
    }

    func finalize() -> UInt64 {
        var x = h
        x ^= x >> 30
        x = x &* 0xBF58_476D_1CE4_E5B9
        x ^= x >> 27
        x = x &* 0x94D0_49BB_1331_11EB
        x ^= x >> 31
        return x
    }

    /// Makes `v` non-zero and unique within `taken`, then records it.
    static func unique(_ value: UInt64, taken: inout Set<UInt64>) -> UInt64 {
        var v = value
        while v == 0 || taken.contains(v) {
            v = v &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        }
        taken.insert(v)
        return v
    }
}
