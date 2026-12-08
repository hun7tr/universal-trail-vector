import Foundation

/// An editable trail network in memory that serializes to `.tvr`.
///
/// The writer follows the pipeline of SPEC.md 8.1 and produces the same bytes
/// as the Python prototype for the same input and settings.
public final class TrailNetwork {
    public typealias Point = (longitude: Double, latitude: Double, elevation: Double?)

    public struct Edge {
        public var startNode: Int
        public var endNode: Int
        public var name: String
        public var points: [GridPoint]
        public var tags: [(key: String, value: String)] = []
    }

    public struct Route {
        public var name: String
        public var entries: [RouteEntry]
        public var alternateOf: Int?
        public var tags: [(key: String, value: String)] = []
    }

    public struct WriteOptions {
        /// Tolerances of the levels above level 0, in meters.
        public var levelTolerances: [Double] = [10, 40, 160, 640, 2560]
        public var maxChunkVertices = 1024
        /// Recorded as the tolerance of level 0 (informative).
        public var simplifyMeters = 1.0
        /// Minimum climb or drop that counts for ascent and descent, meters.
        public var ascentThreshold = 5.0
        public init() {}
    }

    public let coordinatePrecision: Int
    public let elevationPrecision: Int
    public let hasElevation: Bool
    public private(set) var nodes: [GridPoint] = []
    public private(set) var edges: [Edge] = []
    public private(set) var routes: [Route] = []
    public private(set) var fileTags: [(key: String, value: String)] = []

    private struct Key: Hashable { let x: Int32, y: Int32 }
    private var nodeIndex: [Key: Int] = [:]
    let gridUnits: Int64
    let elevationUnits: Int64
    let wrapSpan: Int64

    public init(coordinatePrecision: Int = 5, elevationPrecision: Int = 0, hasElevation: Bool = true) {
        precondition((5 ... 7).contains(coordinatePrecision) && (0 ... 2).contains(elevationPrecision))
        self.coordinatePrecision = coordinatePrecision
        self.elevationPrecision = elevationPrecision
        self.hasElevation = hasElevation
        var g: Int64 = 1
        for _ in 0 ..< coordinatePrecision { g *= 10 }
        var e: Int64 = 1
        for _ in 0 ..< elevationPrecision { e *= 10 }
        gridUnits = g
        elevationUnits = e
        wrapSpan = 360 * g
    }

    var cs: Double { Double(gridUnits) }
    var zs: Double { Double(elevationUnits) }

    func wrap(_ value: Int64) -> Int64 {
        var x = value
        let half = wrapSpan / 2
        while x >= half { x -= wrapSpan }
        while x < -half { x += wrapSpan }
        return x
    }

    func quantize(_ p: Point) -> GridPoint {
        let x = wrap(roundHalfUp(p.longitude * cs))
        let y = roundHalfUp(p.latitude * cs)
        var z: Int64 = 0
        if hasElevation, let e = p.elevation { z = roundHalfUp(e * zs) }
        return GridPoint(x: Int32(clamping: x), y: Int32(clamping: y), z: Int32(clamping: z))
    }

    func segmentMeters(_ a: GridPoint, _ b: GridPoint) -> Double {
        Geodesy.segmentDistance(lon1: Double(a.x) / cs, lat1: Double(a.y) / cs, lon2: Double(b.x) / cs, lat2: Double(b.y) / cs)
    }

    private func nodeFor(_ v: GridPoint) -> Int {
        let key = Key(x: v.x, y: v.y)
        if let i = nodeIndex[key] { return i }
        nodes.append(v)
        nodeIndex[key] = nodes.count - 1
        return nodes.count - 1
    }

    /// Adds a polyline as an edge. Line ends that coincide on the grid become
    /// shared nodes. Returns the edge index, or nil if the line has fewer than
    /// two distinct points.
    @discardableResult
    public func addLine(_ points: [Point], name: String = "", simplifyMeters: Double = 1.0) -> Int? {
        var pts: [GridPoint] = []
        pts.reserveCapacity(points.count)
        for p in points {
            let v = quantize(p)
            if let last = pts.last, last.sameHorizontal(v) { continue }
            pts.append(v)
        }
        guard pts.count >= 2 else { return nil }

        // Densify segments longer than 1 km (SPEC.md section 6).
        var dense: [GridPoint] = [pts[0]]
        dense.reserveCapacity(pts.count)
        for k in 1 ..< pts.count {
            let a = pts[k - 1], b = pts[k]
            let d = segmentMeters(a, b)
            if d > TVRFormat.maxSegmentMeters {
                let n = Int((d / TVRFormat.maxSegmentMeters).rounded(.up))
                let dxw = wrap(Int64(b.x) - Int64(a.x))
                let dy = Int64(b.y) - Int64(a.y)
                let dz = Int64(b.z) - Int64(a.z)
                for i in 1 ..< n {
                    let t = Double(i) / Double(n)
                    let v = GridPoint(x: Int32(clamping: wrap(Int64(a.x) + roundHalfUp(Double(dxw) * t))),
                                      y: Int32(clamping: Int64(a.y) + roundHalfUp(Double(dy) * t)),
                                      z: Int32(clamping: Int64(a.z) + roundHalfUp(Double(dz) * t)))
                    if !v.sameHorizontal(dense[dense.count - 1]) { dense.append(v) }
                }
            }
            if !b.sameHorizontal(dense[dense.count - 1]) { dense.append(b) }
        }
        pts = dense

        if simplifyMeters > 0, pts.count > 2 {
            let xyz = pts.map { v in
                Geodesy.ecef(lon: Double(v.x) / cs, lat: Double(v.y) / cs, h: hasElevation ? Double(v.z) / zs : 0.0)
            }
            let imp = douglasPeuckerImportance(xyz, maxChord: TVRFormat.maxSegmentMeters)
            pts = zip(pts, imp).filter { $0.1 > simplifyMeters }.map { $0.0 }
        }
        let s = nodeFor(pts[0])
        let e = nodeFor(pts[pts.count - 1])
        pts[0] = nodes[s]
        pts[pts.count - 1] = nodes[e]
        edges.append(Edge(startNode: s, endNode: e, name: name, points: pts))
        return edges.count - 1
    }

    /// Adds a route. Peer routes leave `alternateOf` nil; an alternate names
    /// the index of its parent route.
    @discardableResult
    public func addRoute(name: String, entries: [RouteEntry], alternateOf: Int? = nil,
                         tags: [(key: String, value: String)] = []) -> Int
    {
        routes.append(Route(name: name, entries: entries, alternateOf: alternateOf, tags: tags))
        return routes.count - 1
    }

    /// Sets a file tag, keeping the position of an existing key.
    public func setFileTag(_ key: String, _ value: String) {
        if let i = fileTags.firstIndex(where: { $0.key == key }) {
            fileTags[i].value = value
        } else {
            fileTags.append((key, value))
        }
    }

    // MARK: Serialization

    public func write(to url: URL, options: WriteOptions = WriteOptions()) throws {
        try serialize(options: options).write(to: url)
    }

    public func serialize(options: WriteOptions = WriteOptions()) throws -> Data {
        guard !edges.isEmpty else { throw TVRError("network has no edges") }
        guard (2 ... TVRFormat.maxChunkVertices).contains(options.maxChunkVertices) else {
            throw TVRError("maxChunkVertices out of range")
        }
        for (ri, r) in routes.enumerated() {
            guard !r.entries.isEmpty, r.entries.allSatisfy({ $0.edge < edges.count }) else {
                throw TVRError("route \(ri): bad entries")
            }
        }

        var strings: [String] = [""]
        var stringIndex: [String: UInt32] = ["": 0]
        func sidx(_ s: String) -> UInt32 {
            if let i = stringIndex[s] { return i }
            let i = UInt32(strings.count)
            stringIndex[s] = i
            strings.append(s)
            return i
        }

        // Levels: Douglas–Peucker on the level-0 vertices, nested by construction.
        let perEdgeImportance: [[Double]] = edges.map { e in
            let pts2 = e.points.map { Geodesy.ecef(lon: Double($0.x) / cs, lat: Double($0.y) / cs) }
            return pts2.count > 2 ? douglasPeuckerImportance(pts2) : [Double](repeating: .infinity, count: pts2.count)
        }
        var levelTolerances: [Double] = [options.simplifyMeters]
        var levelIndices: [[[Int]]] = [edges.map { Array($0.points.indices) }]
        for tol in options.levelTolerances {
            let idx = perEdgeImportance.map { imp in imp.indices.filter { imp[$0] > tol } }
            let kept = idx.reduce(0) { $0 + $1.count }
            let previous = levelIndices[levelIndices.count - 1].reduce(0) { $0 + $1.count }
            if Double(kept) >= 0.8 * Double(previous) { continue } // hardly removes vertices
            levelTolerances.append(tol)
            levelIndices.append(idx)
        }

        // Level-0 distances.
        let cumulative: [[Double]] = edges.map { e in
            var c = [0.0]
            c.reserveCapacity(e.points.count)
            for k in 1 ..< e.points.count { c.append(c[k - 1] + segmentMeters(e.points[k - 1], e.points[k])) }
            return c
        }

        func ascentDescent(_ zs: [Double]) -> (UInt32, UInt32) {
            var up = 0.0, down = 0.0
            var ref = zs[0]
            for z in zs.dropFirst() {
                if z - ref >= options.ascentThreshold {
                    up += z - ref
                    ref = z
                } else if ref - z >= options.ascentThreshold {
                    down += ref - z
                    ref = z
                }
            }
            return (UInt32(clamping: roundHalfUp(up * 10)), UInt32(clamping: roundHalfUp(down * 10)))
        }

        // Stable ids (deterministic, as in the prototype).
        var takenNodes = Set<UInt64>(), takenEdges = Set<UInt64>(), takenRoutes = Set<UInt64>()
        let nodeIDs: [UInt64] = nodes.map { n in
            var h = StableIDHasher()
            h.update(Array("node".utf8))
            var w = ByteWriter()
            w.i32(n.x)
            w.i32(n.y)
            h.update(w.bytes)
            return StableIDHasher.unique(h.finalize(), taken: &takenNodes)
        }
        var edgeIDs: [UInt64] = []
        var edgeAscent: [(UInt32, UInt32)] = []
        for e in edges {
            var h = StableIDHasher()
            h.update(Array("edge".utf8))
            var w = ByteWriter()
            for v in e.points {
                w.i32(v.x)
                w.i32(v.y)
                w.i32(v.z)
            }
            h.update(w.bytes)
            edgeIDs.append(StableIDHasher.unique(h.finalize(), taken: &takenEdges))
            edgeAscent.append(hasElevation ? ascentDescent(e.points.map { Double($0.z) / zs }) : (0, 0))
        }

        // Chunks per level; GEOM holds the coarsest level first (SPEC.md 8.4).
        struct PendingChunk {
            var edge: Int, first: Int, count: Int, anchor: GridPoint, startMM: UInt64, bbox: BBox
            var payload: [UInt8]
            var offset = 0
        }
        var chunkRecords: [[PendingChunk]] = []
        for li in levelTolerances.indices {
            var records: [PendingChunk] = []
            for (ei, e) in edges.enumerated() {
                let idx = levelIndices[li][ei]
                let n = idx.count
                var start = 0
                while true {
                    let end = min(start + options.maxChunkVertices - 1, n - 1)
                    let vs = idx[start ... end].map { e.points[$0] }
                    var payload: [UInt8] = []
                    payload.reserveCapacity(vs.count * 3)
                    for k in 1 ..< vs.count {
                        let a = vs[k - 1], b = vs[k]
                        appendVarint(&payload, zigzagEncode(Int32(truncatingIfNeeded: wrap(Int64(b.x) - Int64(a.x)))))
                        appendVarint(&payload, zigzagEncode(Int32(truncatingIfNeeded: Int64(b.y) - Int64(a.y))))
                        if hasElevation {
                            appendVarint(&payload, zigzagEncode(Int32(truncatingIfNeeded: Int64(b.z) - Int64(a.z))))
                        }
                    }
                    records.append(PendingChunk(edge: ei, first: start, count: vs.count, anchor: vs[0],
                                                startMM: UInt64(roundHalfUp(cumulative[ei][idx[start]] * 1000)),
                                                bbox: BBox(points: vs), payload: payload))
                    if end == n - 1 { break }
                    start = end
                }
            }
            chunkRecords.append(records)
        }
        var geometry: [UInt8] = []
        for li in levelTolerances.indices.reversed() {
            for k in chunkRecords[li].indices {
                chunkRecords[li][k].offset = geometry.count
                geometry.append(contentsOf: chunkRecords[li][k].payload)
            }
        }

        // Tables.
        var nodeTable = ByteWriter()
        for (i, n) in nodes.enumerated() {
            nodeTable.u64(nodeIDs[i])
            nodeTable.i32(n.x)
            nodeTable.i32(n.y)
            nodeTable.i32(n.z)
            nodeTable.u32(0)
        }
        var edgeTable = ByteWriter()
        for (ei, e) in edges.enumerated() {
            edgeTable.u64(edgeIDs[ei])
            edgeTable.u32(UInt32(e.startNode))
            edgeTable.u32(UInt32(e.endNode))
            edgeTable.u32(sidx(e.name))
            edgeTable.u32(0)
            edgeTable.u64(UInt64(roundHalfUp(cumulative[ei][cumulative[ei].count - 1] * 1000)))
            edgeTable.u32(edgeAscent[ei].0)
            edgeTable.u32(edgeAscent[ei].1)
            edgeTable.u32(UInt32(e.points.count))
            edgeTable.u32(0)
            edgeTable.bbox(BBox(points: e.points))
        }
        var entries: [UInt32] = []
        var routeTable = ByteWriter()
        for r in routes {
            let first = entries.count
            var length: UInt64 = 0
            var up: UInt32 = 0, down: UInt32 = 0
            for entry in r.entries {
                entries.append(UInt32(entry.edge) << 1 | (entry.reversed ? 1 : 0))
                length += UInt64(roundHalfUp(cumulative[entry.edge][cumulative[entry.edge].count - 1] * 1000))
                let (a, d) = edgeAscent[entry.edge]
                if entry.reversed {
                    up &+= d
                    down &+= a
                } else {
                    up &+= a
                    down &+= d
                }
            }
            var h = StableIDHasher()
            h.update(Array("route".utf8))
            h.update(Array(r.name.utf8))
            var w = ByteWriter()
            for entry in r.entries {
                w.u64(edgeIDs[entry.edge])
                w.bytes.append(entry.reversed ? 1 : 0)
            }
            h.update(w.bytes)
            let rid = StableIDHasher.unique(h.finalize(), taken: &takenRoutes)
            routeTable.u64(rid)
            routeTable.u32(sidx(r.name))
            routeTable.u32(0)
            routeTable.u32(r.alternateOf.map { UInt32($0 + 1) } ?? 0)
            routeTable.u32(UInt32(first))
            routeTable.u32(UInt32(r.entries.count))
            routeTable.u32(0)
            routeTable.u64(length)
            routeTable.u32(up)
            routeTable.u32(down)
        }
        var entryTable = ByteWriter()
        for v in entries { entryTable.u32(v) }
        var levelTable = ByteWriter()
        var chunkTable = ByteWriter()
        var chunkCount = 0
        for (li, tol) in levelTolerances.enumerated() {
            levelTable.u32(UInt32(clamping: roundHalfUp(tol * 1000)))
            levelTable.u32(UInt32(chunkCount))
            levelTable.u32(UInt32(chunkRecords[li].count))
            levelTable.u32(0)
            for c in chunkRecords[li] {
                chunkTable.u64(UInt64(c.offset))
                chunkTable.u32(UInt32(c.payload.count))
                chunkTable.u32(UInt32(c.edge))
                chunkTable.u32(UInt32(c.first))
                chunkTable.u32(UInt32(c.count))
                chunkTable.i32(c.anchor.x)
                chunkTable.i32(c.anchor.y)
                chunkTable.i32(c.anchor.z)
                chunkTable.u32(0)
                chunkTable.u64(c.startMM)
                chunkTable.bbox(c.bbox)
            }
            chunkCount += chunkRecords[li].count
        }

        var tagRows: [(UInt32, UInt32, UInt32, UInt32)] = []
        for (k, v) in fileTags { tagRows.append((0, 0, sidx(k), sidx(v))) }
        for (ei, e) in edges.enumerated() {
            for (k, v) in e.tags { tagRows.append((2, UInt32(ei), sidx(k), sidx(v))) }
        }
        for (ri, r) in routes.enumerated() {
            for (k, v) in r.tags { tagRows.append((3, UInt32(ri), sidx(k), sidx(v))) }
        }
        tagRows.sort { $0 < $1 }
        var tagTable = ByteWriter()
        for t in tagRows {
            tagTable.u32(t.0)
            tagTable.u32(t.1)
            tagTable.u32(t.2)
            tagTable.u32(t.3)
        }

        var stringTable = ByteWriter()
        let encoded = strings.map { Array($0.utf8) }
        stringTable.u32(UInt32(encoded.count))
        var offset: UInt32 = 0
        stringTable.u32(0)
        for s in encoded {
            offset += UInt32(s.count)
            stringTable.u32(offset)
        }
        for s in encoded { stringTable.append(s) }

        // Assemble: header, section table, 8-byte aligned sections.
        let sections: [(UInt32, [UInt8], Int)] = [
            (SectionType.strings, stringTable.bytes, 0),
            (SectionType.tags, tagTable.bytes, tagRows.count),
            (SectionType.nodes, nodeTable.bytes, nodes.count),
            (SectionType.edges, edgeTable.bytes, edges.count),
            (SectionType.routes, routeTable.bytes, routes.count),
            (SectionType.routeEntries, entryTable.bytes, entries.count),
            (SectionType.levels, levelTable.bytes, levelTolerances.count),
            (SectionType.chunks, chunkTable.bytes, chunkCount),
            (SectionType.geometry, geometry, 0),
        ]
        var table = ByteWriter()
        var body: [UInt8] = []
        var pos = TVRFormat.headerSize + TVRFormat.sectionEntrySize * sections.count
        for (type, bytes, count) in sections {
            let pad = (8 - pos % 8) % 8
            body.append(contentsOf: [UInt8](repeating: 0, count: pad))
            pos += pad
            table.u32(type)
            table.u32(type == SectionType.tags ? 0 : TVRFormat.sectionCritical)
            table.u64(UInt64(pos))
            table.u64(UInt64(bytes.count))
            table.u32(CRC32.checksum(bytes))
            table.u32(UInt32(count))
            body.append(contentsOf: bytes)
            pos += bytes.count
        }
        var header = ByteWriter()
        header.append(TVRFormat.magic)
        header.u16(TVRFormat.versionMajor)
        header.u16(TVRFormat.versionMinor)
        header.u32(UInt32(TVRFormat.headerSize))
        header.u32(hasElevation ? TVRFormat.flagElevation : 0)
        header.i8(Int8(coordinatePrecision))
        header.i8(Int8(elevationPrecision))
        header.u16(0)
        header.u32(UInt32(sections.count))
        header.u32(0)
        header.u64(UInt64(TVRFormat.headerSize))
        header.bbox(BBox(points: edges.lazy.flatMap { $0.points }))
        header.u32(0)
        header.u32(CRC32.checksum(table.bytes, continuing: CRC32.checksum(header.bytes)))
        precondition(header.bytes.count == TVRFormat.headerSize)
        return Data(header.bytes + table.bytes + body)
    }
}
