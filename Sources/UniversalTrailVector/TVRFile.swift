import Foundation

/// A `.tvr` file opened for reading.
///
/// Opening parses the header and all tables (a few kilobytes even for long
/// trails). Geometry stays in the (memory-mapped) data and is decoded per
/// chunk on demand.
public final class TVRFile {
    public let data: Data
    public let versionMajor: UInt16
    public let versionMinor: UInt16
    public let hasElevation: Bool
    public let coordinatePrecision: Int
    public let elevationPrecision: Int
    public let bbox: BBox
    public let strings: [String]
    public let tags: [TagRecord]
    public let nodes: [NodeRecord]
    public let edges: [EdgeRecord]
    public let routes: [RouteRecord]
    public let routeEntries: [RouteEntry]
    public let levels: [LevelRecord]
    public let chunks: [ChunkRecord]
    public let sections: [SectionInfo]
    /// Map layers (SPEC.md 1.7), nil if the file has none or they are broken
    /// (then `warnings` says why).
    public let map: TVRMap?
    public internal(set) var warnings: [String]

    /// Grid units per degree (10^p) and elevation units per meter (10^q).
    public let gridUnitsPerDegree: Double
    public let elevationUnitsPerMeter: Double

    let geometryRange: Range<Int>
    /// Chunk index ranges per level and edge.
    let edgeChunks: [[Range<Int>]]
    let wrapSpan: Int64
    let maxLatitude: Int64

    public struct SectionInfo {
        public let type: String
        public let offset: Int
        public let length: Int
        public let count: Int
        public let critical: Bool
    }

    /// Opens a file. The data is memory-mapped where the platform allows it.
    public convenience init(contentsOf url: URL, verifyChecksums: Bool = true) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        try self.init(data: data, verifyChecksums: verifyChecksums)
    }

    public init(data: Data, verifyChecksums: Bool = true) throws {
        let p = try data.withUnsafeBytes { raw in try Parsed(raw, verifyChecksums: verifyChecksums) }
        self.data = data
        versionMajor = p.versionMajor
        versionMinor = p.versionMinor
        hasElevation = p.hasElevation
        coordinatePrecision = p.coordinatePrecision
        elevationPrecision = p.elevationPrecision
        bbox = p.bbox
        strings = p.strings
        tags = p.tags
        nodes = p.nodes
        edges = p.edges
        routes = p.routes
        routeEntries = p.routeEntries
        levels = p.levels
        chunks = p.chunks
        sections = p.sections
        map = p.map
        warnings = p.warnings
        geometryRange = p.geometryRange
        edgeChunks = p.edgeChunks
        var g: Int64 = 1
        for _ in 0 ..< coordinatePrecision { g *= 10 }
        var e: Int64 = 1
        for _ in 0 ..< elevationPrecision { e *= 10 }
        gridUnitsPerDegree = Double(g)
        elevationUnitsPerMeter = Double(e)
        wrapSpan = 360 * g
        maxLatitude = 90 * g
    }

    // MARK: Strings and tags

    public func string(_ index: Int) -> String { strings[index] }

    public func tags(_ kind: TagRecord.Kind, index: Int = 0) -> [(key: String, value: String)] {
        tags.filter { $0.kind == kind.rawValue && $0.index == index }
            .map { (key: strings[$0.key], value: strings[$0.value]) }
    }

    public func fileTag(_ key: String) -> String? {
        tags(.file).first { $0.key == key }?.value
    }

    // MARK: Routes

    /// The entries of a route, in walking order (empty for a group).
    public func entries(route: Int) -> ArraySlice<RouteEntry> {
        routeEntries[routes[route].entryRange]
    }

    /// Routes that are part of a route or group, in file order.
    public func parts(of route: Int) -> [Int] {
        routes.indices.filter { routes[$0].partOf == route }
    }

    // MARK: Coordinates

    public func degrees(_ p: GridPoint) -> (longitude: Double, latitude: Double) {
        (Double(p.x) / gridUnitsPerDegree, Double(p.y) / gridUnitsPerDegree)
    }

    public func elevation(_ p: GridPoint) -> Double? {
        hasElevation ? Double(p.z) / elevationUnitsPerMeter : nil
    }

    func segmentMeters(_ a: GridPoint, _ b: GridPoint) -> Double {
        Geodesy.segmentDistance(lon1: Double(a.x) / gridUnitsPerDegree, lat1: Double(a.y) / gridUnitsPerDegree,
                                lon2: Double(b.x) / gridUnitsPerDegree, lat2: Double(b.y) / gridUnitsPerDegree)
    }

    @inline(__always) func wrap(_ x: Int64) -> Int64 {
        var v = x
        let half = wrapSpan / 2
        while v >= half { v -= wrapSpan }
        while v < -half { v += wrapSpan }
        return v
    }

    // MARK: Geometry

    /// Decodes one chunk into its vertices (anchor first).
    public func decodeChunk(_ index: Int) throws -> [GridPoint] {
        var out: [GridPoint] = []
        try data.withUnsafeBytes { raw in try decode(chunks[index], raw, into: &out) }
        return out
    }

    func decode(_ c: ChunkRecord, _ raw: UnsafeRawBufferPointer, into out: inout [GridPoint]) throws {
        out.reserveCapacity(out.count + c.vertexCount)
        var x = Int64(c.anchor.x), y = Int64(c.anchor.y), z = Int64(c.anchor.z)
        out.append(c.anchor)
        var pos = geometryRange.lowerBound + c.geomOffset
        let end = pos + c.geomLength
        let hasZ = hasElevation
        for _ in 1 ..< c.vertexCount {
            let dx = try readVarint(raw, &pos, end: end)
            let dy = try readVarint(raw, &pos, end: end)
            x = wrap(x + Int64(zigzagDecode(dx)))
            y += Int64(zigzagDecode(dy))
            if hasZ {
                let dz = try readVarint(raw, &pos, end: end)
                z += Int64(zigzagDecode(dz))
            }
            guard y >= -maxLatitude, y <= maxLatitude else { throw TVRError("latitude out of range") }
            guard z >= Int64(Int32.min), z <= Int64(Int32.max) else { throw TVRError("elevation out of range") }
            out.append(GridPoint(x: Int32(x), y: Int32(y), z: Int32(z)))
        }
        guard pos == end else { throw TVRError("chunk payload has \(end - pos) unused bytes") }
    }

    /// All vertices of an edge at a level, in stored direction.
    public func vertices(edge: Int, level: Int = 0) throws -> [GridPoint] {
        var out: [GridPoint] = []
        try data.withUnsafeBytes { raw in
            for ci in edgeChunks[level][edge] {
                if !out.isEmpty { out.removeLast() } // one vertex overlap
                try decode(chunks[ci], raw, into: &out)
            }
        }
        return out
    }

    /// Indices of the chunks of a level whose bounding box intersects `box`.
    public func chunkIndices(level: Int, intersecting box: BBox) -> [Int] {
        levels[level].chunkRange.filter { chunks[$0].bbox.intersects(box) }
    }

    /// The coarsest level whose tolerance is at most `meters`, for example the
    /// ground size of one screen point at the current zoom.
    public func level(forTolerance meters: Double) -> Int {
        var best = 0
        for (i, l) in levels.enumerated() where Double(l.toleranceMM) / 1000 <= meters { best = i }
        return best
    }

    /// Size figures of one level, for example for a size display.
    public struct LevelSummary: Hashable {
        /// Maximum deviation from level 0 in meters (for level 0: from the
        /// source data, informative).
        public var tolerance: Double
        public var chunks: Int
        /// Vertices of all edges. The vertex that consecutive chunks of an
        /// edge share counts once.
        public var vertices: Int
        /// Bytes of geometry in `GEOM`.
        public var payloadBytes: Int
    }

    public func summary(level: Int) -> LevelSummary {
        let l = levels[level]
        var vertices = 0
        for range in edgeChunks[level] where !range.isEmpty { // chunks of one edge
            vertices += range.reduce(0) { $0 + chunks[$1].vertexCount } - (range.count - 1)
        }
        let bytes = l.chunkRange.reduce(0) { $0 + chunks[$1].geomLength }
        return LevelSummary(tolerance: Double(l.toleranceMM) / 1000, chunks: l.chunkCount, vertices: vertices,
                            payloadBytes: bytes)
    }

    /// A bounding box around a position, in grid units.
    public func box(longitude: Double, latitude: Double, radius: Double) -> BBox {
        let s = Geodesy.metersPerDegree(latitude: latitude)
        let dLat = radius / s.lat
        let cosLimit = max(s.lon, 1.0)
        let dLon = radius / cosLimit
        func g(_ v: Double) -> Int32 {
            Int32(clamping: Int64((v * gridUnitsPerDegree).rounded(.towardZero)))
        }
        let minLon = longitude - dLon, maxLon = longitude + dLon
        if minLon < -180 || maxLon >= 180 { // crosses the antimeridian: all longitudes
            return BBox(minX: g(-180), minY: g(latitude - dLat) - 1, maxX: g(180), maxY: g(latitude + dLat) + 1)
        }
        return BBox(minX: g(minLon) - 1, minY: g(latitude - dLat) - 1, maxX: g(maxLon) + 1, maxY: g(latitude + dLat) + 1)
    }
}

// MARK: - Parsing

private struct Parsed {
    var versionMajor: UInt16 = 0
    var versionMinor: UInt16 = 0
    var hasElevation = false
    var coordinatePrecision = 0
    var elevationPrecision = 0
    var bbox = BBox(minX: 0, minY: 0, maxX: 0, maxY: 0)
    var strings: [String] = []
    var tags: [TagRecord] = []
    var nodes: [NodeRecord] = []
    var edges: [EdgeRecord] = []
    var routes: [RouteRecord] = []
    var routeEntries: [RouteEntry] = []
    var levels: [LevelRecord] = []
    var chunks: [ChunkRecord] = []
    var sections: [TVRFile.SectionInfo] = []
    var map: TVRMap?
    var warnings: [String] = []
    var geometryRange: Range<Int> = 0 ..< 0
    var edgeChunks: [[Range<Int>]] = []

    init(_ raw: UnsafeRawBufferPointer, verifyChecksums: Bool) throws {
        let r = ByteReader(buf: raw)
        guard raw.count >= TVRFormat.headerSize else { throw TVRError("file shorter than header") }
        guard Array(raw[0 ..< 8]) == TVRFormat.magic else { throw TVRError("bad magic") }
        versionMajor = r.u16(8)
        versionMinor = r.u16(10)
        guard versionMajor == TVRFormat.versionMajor else {
            throw TVRError("unsupported major version \(versionMajor)")
        }
        // Before 1.0 every draft may be incompatible (SPEC.md 3.1).
        guard versionMajor != 0 || TVRFormat.readableMinorVersions.contains(versionMinor) else {
            throw TVRError("unsupported draft version 0.\(versionMinor)")
        }
        guard r.u32(12) == UInt32(TVRFormat.headerSize) else { throw TVRError("bad header size") }
        let flags = r.u32(16)
        hasElevation = flags & TVRFormat.flagElevation != 0
        coordinatePrecision = Int(r.i8(20))
        elevationPrecision = Int(r.i8(21))
        guard (5 ... 7).contains(coordinatePrecision), (0 ... 2).contains(elevationPrecision) else {
            throw TVRError("precision out of range")
        }
        let sectionCount = Int(r.u32(24))
        let tableOffset = r.u64(32)
        bbox = r.bbox(40)
        guard tableOffset >= UInt64(TVRFormat.headerSize),
              tableOffset <= UInt64(raw.count),
              UInt64(sectionCount) * UInt64(TVRFormat.sectionEntrySize) <= UInt64(raw.count) - tableOffset
        else { throw TVRError("section table out of bounds") }
        let tableStart = Int(tableOffset)
        let tableEnd = tableStart + sectionCount * TVRFormat.sectionEntrySize
        let headerCRC = CRC32.checksum(r.slice(tableStart ..< tableEnd), continuing: CRC32.checksum(r.slice(0 ..< 60)))
        guard headerCRC == r.u32(60) else { throw TVRError("header CRC mismatch") }

        // Section table
        let recordSizes: [UInt32: Int] = [
            SectionType.tags: TVRFormat.tagRecordSize, SectionType.nodes: TVRFormat.nodeRecordSize,
            SectionType.edges: TVRFormat.edgeRecordSize, SectionType.routes: TVRFormat.routeRecordSize,
            SectionType.routeEntries: TVRFormat.routeEntrySize, SectionType.levels: TVRFormat.levelRecordSize,
            SectionType.chunks: TVRFormat.chunkRecordSize,
        ]
        var found: [UInt32: (range: Range<Int>, count: Int)] = [:]
        var mapSections: [UInt32: (range: Range<Int>, count: Int)] = [:]
        var seen = Set<UInt32>()
        var spans: [(Range<Int>, String)] = []
        for i in 0 ..< sectionCount {
            let base = tableStart + i * TVRFormat.sectionEntrySize
            let type = r.u32(base)
            let sflags = r.u32(base + 4)
            let offset = r.u64(base + 8)
            let length = r.u64(base + 16)
            let crc = r.u32(base + 24)
            let count = Int(r.u32(base + 28))
            let name = SectionType.name(type)
            guard seen.insert(type).inserted else { throw TVRError("duplicate section \(name)") }
            guard offset % 8 == 0 else { throw TVRError("section \(name) not 8-byte aligned") }
            guard offset <= UInt64(raw.count), length <= UInt64(raw.count) - offset else {
                throw TVRError("section \(name) out of bounds")
            }
            let range = Int(offset) ..< Int(offset + length)
            if verifyChecksums, CRC32.checksum(r.slice(range)) != crc {
                throw TVRError("CRC mismatch in \(name)")
            }
            if SectionType.map.contains(type) { // checked below; a broken map does not stop the trail
                mapSections[type] = (range, count)
                spans.append((range, name))
                sections.append(.init(type: name, offset: range.lowerBound, length: range.count, count: count,
                                      critical: sflags & TVRFormat.sectionCritical != 0))
                continue
            }
            let known = recordSizes[type] != nil || type == SectionType.strings || type == SectionType.geometry
            if !known {
                if sflags & TVRFormat.sectionCritical != 0 { throw TVRError("unknown critical section \(name)") }
                warnings.append("ignored unknown section \(name)")
                continue
            }
            if let size = recordSizes[type], range.count != count * size {
                throw TVRError("section \(name): length \(range.count) != \(count) x \(size)")
            }
            found[type] = (range, count)
            spans.append((range, name))
            sections.append(.init(type: name, offset: range.lowerBound, length: range.count, count: count,
                                  critical: sflags & TVRFormat.sectionCritical != 0))
        }
        spans.sort { $0.0.lowerBound < $1.0.lowerBound }
        for k in spans.indices.dropFirst() where spans[k].0.lowerBound < spans[k - 1].0.upperBound {
            throw TVRError("sections \(spans[k - 1].1) and \(spans[k].1) overlap")
        }
        for type in SectionType.required where found[type] == nil {
            throw TVRError("missing required section \(SectionType.name(type))")
        }

        // Strings
        let sRange = found[SectionType.strings]!.range
        guard sRange.count >= 4 else { throw TVRError("string table too short") }
        let n = Int(r.u32(sRange.lowerBound))
        guard n >= 1, 4 * (n + 2) <= sRange.count else { throw TVRError("bad string count") }
        let dataStart = sRange.lowerBound + 4 * (n + 2)
        var offsets: [Int] = []
        offsets.reserveCapacity(n + 1)
        for i in 0 ... n { offsets.append(Int(r.u32(sRange.lowerBound + 4 + 4 * i))) }
        guard offsets[0] == 0, offsets[1] == 0 else { throw TVRError("string 0 must be empty") }
        guard zip(offsets, offsets.dropFirst()).allSatisfy({ $0 <= $1 }), dataStart + offsets[n] == sRange.upperBound
        else { throw TVRError("bad string offsets") }
        strings.reserveCapacity(n)
        for i in 0 ..< n {
            let bytes = r.slice(dataStart + offsets[i] ..< dataStart + offsets[i + 1])
            guard let s = String(bytes: bytes, encoding: .utf8) else { throw TVRError("string \(i) is not UTF-8") }
            strings.append(s)
        }
        let stringCount = strings.count
        func checkString(_ i: Int) throws -> Int {
            guard i < stringCount else { throw TVRError("string index \(i) out of range") }
            return i
        }

        // Tags
        if let t = found[SectionType.tags] {
            for i in 0 ..< t.count {
                let o = t.range.lowerBound + i * TVRFormat.tagRecordSize
                tags.append(TagRecord(kind: r.u32(o), index: Int(r.u32(o + 4)), key: try checkString(Int(r.u32(o + 8))),
                                      value: try checkString(Int(r.u32(o + 12)))))
            }
        }

        // Nodes
        let nd = found[SectionType.nodes]!
        for i in 0 ..< nd.count {
            let o = nd.range.lowerBound + i * TVRFormat.nodeRecordSize
            nodes.append(NodeRecord(id: r.u64(o), point: GridPoint(x: r.i32(o + 8), y: r.i32(o + 12), z: r.i32(o + 16)),
                                    flags: r.u32(o + 20)))
        }

        // Edges
        let ed = found[SectionType.edges]!
        for i in 0 ..< ed.count {
            let o = ed.range.lowerBound + i * TVRFormat.edgeRecordSize
            let e = EdgeRecord(id: r.u64(o), startNode: Int(r.u32(o + 8)), endNode: Int(r.u32(o + 12)),
                               name: try checkString(Int(r.u32(o + 16))), flags: r.u32(o + 20), lengthMM: r.u64(o + 24),
                               ascentDM: r.u32(o + 32), descentDM: r.u32(o + 36), vertexCount: Int(r.u32(o + 40)),
                               bbox: r.bbox(o + 48))
            guard e.startNode < nodes.count, e.endNode < nodes.count else {
                throw TVRError("edge \(i): node index out of range")
            }
            guard e.vertexCount >= 2 else { throw TVRError("edge \(i): fewer than 2 vertices") }
            edges.append(e)
        }

        // Route entries and routes
        // Version 0.1 had no gap bit: the edge index was e >> 1 (SPEC.md 3.1).
        let hasGaps = versionMajor > 0 || versionMinor >= 2
        let re = found[SectionType.routeEntries]!
        for i in 0 ..< re.count {
            let v = r.u32(re.range.lowerBound + 4 * i)
            let entry = hasGaps ? RouteEntry(edge: Int(v >> 2), reversed: v & 1 == 1, gapBefore: v & 2 == 2)
                : RouteEntry(edge: Int(v >> 1), reversed: v & 1 == 1)
            guard entry.edge < edges.count else { throw TVRError("route entry \(i): edge index out of range") }
            routeEntries.append(entry)
        }
        let ro = found[SectionType.routes]!
        for i in 0 ..< ro.count {
            let o = ro.range.lowerBound + i * TVRFormat.routeRecordSize
            let alt = Int(r.u32(o + 16)), part = Int(r.u32(o + 28))
            let route = RouteRecord(id: r.u64(o), name: try checkString(Int(r.u32(o + 8))), flags: r.u32(o + 12),
                                    alternateOf: alt == 0 ? nil : alt - 1, firstEntry: Int(r.u32(o + 20)),
                                    entryCount: Int(r.u32(o + 24)), partOf: part == 0 ? nil : part - 1,
                                    lengthMM: r.u64(o + 32), ascentDM: r.u32(o + 40), descentDM: r.u32(o + 44))
            if hasGaps {
                guard route.flags & ~0xF == 0 else { throw TVRError("route \(i): unknown flag bits") }
            } else {
                guard route.flags == 0, part == 0 else {
                    throw TVRError("route \(i): flags and reserved must be 0 in version 0.1")
                }
            }
            guard route.firstEntry + route.entryCount <= routeEntries.count else {
                throw TVRError("route \(i): bad entry range")
            }
            if route.role == .group {
                guard route.entryCount == 0, route.lengthMM == 0, route.ascentDM == 0, route.descentDM == 0 else {
                    throw TVRError("route \(i): a group has no entries, length, ascent or descent")
                }
            } else {
                guard route.entryCount >= 1 else { throw TVRError("route \(i): no entries") }
                guard !routeEntries[route.firstEntry].gapBefore else {
                    throw TVRError("route \(i): first entry has a gap")
                }
            }
            if let a = route.alternateOf, a >= ro.count { throw TVRError("route \(i): alternate_of out of range") }
            if let p = route.partOf, p >= ro.count { throw TVRError("route \(i): part_of out of range") }
            routes.append(route)
        }

        // Levels and chunks
        let lv = found[SectionType.levels]!
        for i in 0 ..< lv.count {
            let o = lv.range.lowerBound + i * TVRFormat.levelRecordSize
            levels.append(LevelRecord(toleranceMM: r.u32(o), firstChunk: Int(r.u32(o + 4)),
                                      chunkCount: Int(r.u32(o + 8)), flags: r.u32(o + 12)))
        }
        guard !levels.isEmpty else { throw TVRError("no levels") }
        geometryRange = found[SectionType.geometry]!.range
        let ch = found[SectionType.chunks]!
        for i in 0 ..< ch.count {
            let o = ch.range.lowerBound + i * TVRFormat.chunkRecordSize
            guard r.u64(o) <= UInt64(geometryRange.count) else { throw TVRError("chunk \(i): payload out of bounds") }
            let c = ChunkRecord(geomOffset: Int(r.u64(o)), geomLength: Int(r.u32(o + 8)), edge: Int(r.u32(o + 12)),
                                firstVertex: Int(r.u32(o + 16)), vertexCount: Int(r.u32(o + 20)),
                                anchor: GridPoint(x: r.i32(o + 24), y: r.i32(o + 28), z: r.i32(o + 32)),
                                startMM: r.u64(o + 40), bbox: r.bbox(o + 48))
            guard c.edge < edges.count else { throw TVRError("chunk \(i): edge index out of range") }
            guard c.vertexCount >= 2, c.vertexCount <= TVRFormat.maxChunkVertices else {
                throw TVRError("chunk \(i): vertex_count out of range")
            }
            guard c.geomOffset + c.geomLength <= geometryRange.count else {
                throw TVRError("chunk \(i): payload out of bounds")
            }
            chunks.append(c)
        }
        var expected = 0
        for (li, l) in levels.enumerated() {
            if li > 0, l.toleranceMM < levels[li - 1].toleranceMM { throw TVRError("levels not ordered by tolerance") }
            guard l.firstChunk == expected else { throw TVRError("level chunk ranges not contiguous") }
            expected += l.chunkCount
        }
        guard expected == chunks.count else { throw TVRError("chunks not covered by levels") }

        // Chunk ranges per level and edge (records ordered by edge, first_vertex)
        for l in levels {
            var ranges = [Range<Int>?](repeating: nil, count: edges.count)
            var previous: (Int, Int)? = nil
            for ci in l.chunkRange {
                let c = chunks[ci]
                if let p = previous, !(p < (c.edge, c.firstVertex)) {
                    throw TVRError("chunks not ordered by edge and first_vertex")
                }
                previous = (c.edge, c.firstVertex)
                if let existing = ranges[c.edge] {
                    ranges[c.edge] = existing.lowerBound ..< ci + 1
                } else {
                    ranges[c.edge] = ci ..< ci + 1
                }
            }
            var resolved: [Range<Int>] = []
            for (ei, rg) in ranges.enumerated() {
                guard let rg else { throw TVRError("edge \(ei) missing at a level") }
                resolved.append(rg)
            }
            edgeChunks.append(resolved)
        }

        // Map layers (SPEC.md 1.7): readers MAY ignore them, so errors are warnings.
        if !mapSections.isEmpty {
            var g = 1
            for _ in 0 ..< coordinatePrecision { g *= 10 }
            do {
                map = try TVRMap(r, sections: mapSections, stringCount: strings.count, gridUnits: g)
            } catch {
                warnings.append("map ignored: \(error)")
            }
        }
    }
}
