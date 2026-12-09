import Foundation

/// An editable trail network in memory that serializes to `.tvr`.
///
/// The writer follows the pipeline of SPEC.md 8.1 and produces the same bytes
/// as the Python prototype for the same input and settings.
public final class TrailNetwork {
    public typealias Point = (longitude: Double, latitude: Double, elevation: Double?)
    public typealias Tags = [(key: String, value: String)]

    public struct Node {
        public var position: GridPoint
        /// The stable id to write. Nil derives one from the position.
        public var id: UInt64?
        public var tags: Tags = []
    }

    public struct Edge {
        public var startNode: Int
        public var endNode: Int
        public var name: String
        public var points: [GridPoint]
        public var tags: Tags = []
        /// The stable id to write. Nil derives one from the geometry.
        public var id: UInt64?
    }

    public struct Route {
        public var name: String
        /// Edges in walking order; empty for a group.
        public var entries: [RouteEntry]
        public var alternateOf: Int?
        public var tags: Tags = []
        /// The stable id to write. Nil derives one from the name and the edges.
        public var id: UInt64?
        public var role: RouteRole = .none
        /// Index of the route or group this route is part of.
        public var partOf: Int?
    }

    public struct WriteOptions {
        /// Tolerances of the levels above level 0, in meters, increasing.
        /// Finer levels than 160 m do not pay off (SPEC.md 8.1).
        public var levelTolerances: [Double] = [160, 640, 2560]
        public var maxChunkVertices = 1024
        /// Recorded as the tolerance of level 0 (informative): how far level 0
        /// may deviate from the source data, in meters.
        public var simplifyMeters = 1.0
        /// Minimum climb or drop that counts for ascent and descent, meters.
        public var ascentThreshold = 5.0
        public init() {}
    }

    public let coordinatePrecision: Int
    public let elevationPrecision: Int
    public let hasElevation: Bool
    public internal(set) var nodes: [Node] = []
    public internal(set) var edges: [Edge] = []
    public internal(set) var routes: [Route] = []
    public private(set) var fileTags: Tags = []

    private struct Key: Hashable { let x: Int32, y: Int32 }
    private var nodeIndex: [Key: Int] = [:]
    let gridUnits: Int64
    let elevationUnits: Int64
    let wrapSpan: Int64

    /// A network on a grid of 10^-`coordinatePrecision` degrees (5 to 7) with
    /// elevations in units of 10^-`elevationPrecision` meters (0 to 2).
    public init(coordinatePrecision: Int = 5, elevationPrecision: Int = 0, hasElevation: Bool = true) throws {
        guard (5 ... 7).contains(coordinatePrecision) else {
            throw TVRError("coordinate precision must be 5, 6 or 7 (10^-p degrees), not \(coordinatePrecision)")
        }
        guard (0 ... 2).contains(elevationPrecision) else {
            throw TVRError("elevation precision must be 0, 1 or 2 (10^-q meters), not \(elevationPrecision)")
        }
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
        nodes.append(Node(position: v))
        nodeIndex[key] = nodes.count - 1
        return nodes.count - 1
    }

    /// Splits segments longer than 1 km (SPEC.md section 6).
    private func densified(_ pts: [GridPoint]) -> [GridPoint] {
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
        return dense
    }

    private func checkPoint(_ p: Point, _ what: @autoclosure () -> String) throws {
        guard p.longitude.isFinite, abs(p.longitude) <= 360, p.latitude.isFinite, (-90 ... 90).contains(p.latitude) else {
            throw TVRError("\(what()): position \(p.longitude), \(p.latitude) is not a valid longitude and latitude")
        }
        if let e = p.elevation, !e.isFinite || abs(e) > 100_000 {
            throw TVRError("\(what()): elevation \(e) m is out of range")
        }
    }

    /// Adds a polyline as an edge, as the GPX converter does. Line ends that
    /// coincide on the grid become shared nodes. Returns the edge index, or
    /// nil if the line has fewer than two distinct points.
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
        pts = densified(pts)

        if simplifyMeters > 0, pts.count > 2 {
            let xyz = pts.map { v in
                Geodesy.ecef(lon: Double(v.x) / cs, lat: Double(v.y) / cs, h: hasElevation ? Double(v.z) / zs : 0.0)
            }
            let imp = douglasPeuckerImportance(xyz, maxChord: TVRFormat.maxSegmentMeters)
            pts = zip(pts, imp).filter { $0.1 > simplifyMeters }.map { $0.0 }
        }
        let s = nodeFor(pts[0])
        let e = nodeFor(pts[pts.count - 1])
        pts[0] = nodes[s].position
        pts[pts.count - 1] = nodes[e].position
        edges.append(Edge(startNode: s, endNode: e, name: name, points: pts))
        return edges.count - 1
    }

    /// Adds a node, for example a junction or the end of a trail, as an editor
    /// does. Returns its index. Edges attach to nodes by index (`addEdge`) or,
    /// with `addLine`, by grid position.
    ///
    /// Throws if the position is invalid or another node falls on the same
    /// grid position.
    @discardableResult
    public func addNode(_ point: Point, id: UInt64? = nil, tags: Tags = []) throws -> Int {
        try checkPoint(point, "node \(nodes.count)")
        let v = quantize(point)
        let key = Key(x: v.x, y: v.y)
        if let other = nodeIndex[key] {
            throw TVRError("node \(nodes.count) falls on the same grid position as node \(other); "
                + "merge the two nodes or use a finer coordinate precision")
        }
        nodes.append(Node(position: v, id: id, tags: tags))
        nodeIndex[key] = nodes.count - 1
        return nodes.count - 1
    }

    /// Adds an edge between two nodes with exactly the given vertices, as an
    /// editor does. Vertices are quantized, consecutive vertices on the same
    /// grid position merged and segments longer than 1 km split, but nothing
    /// is simplified. The first and last vertex are placed on the nodes.
    /// Returns the edge index.
    ///
    /// Throws if a node index or a position is invalid, or if the edge
    /// collapses to a single grid position.
    @discardableResult
    public func addEdge(_ points: [Point], from startNode: Int, to endNode: Int, name: String = "",
                        id: UInt64? = nil, tags: Tags = []) throws -> Int
    {
        let label = name.isEmpty ? "edge \(edges.count)" : "edge \(edges.count) \"\(name)\""
        guard nodes.indices.contains(startNode), nodes.indices.contains(endNode) else {
            throw TVRError("\(label): node \(nodes.indices.contains(startNode) ? endNode : startNode) does not exist")
        }
        guard points.count >= 2 else { throw TVRError("\(label): needs at least two points") }
        for p in points { try checkPoint(p, label) }

        let start = nodes[startNode].position, end = nodes[endNode].position
        var pts: [GridPoint] = [start]
        pts.reserveCapacity(points.count)
        for p in points.dropFirst().dropLast() {
            let v = quantize(p)
            if !v.sameHorizontal(pts[pts.count - 1]) { pts.append(v) }
        }
        if end.sameHorizontal(pts[pts.count - 1]) {
            guard pts.count > 1 else {
                throw TVRError("\(label): all its points fall on one grid position; "
                    + "delete the edge or use a finer coordinate precision")
            }
            pts[pts.count - 1] = end
        } else {
            pts.append(end)
        }
        edges.append(Edge(startNode: startNode, endNode: endNode, name: name, points: densified(pts),
                          tags: tags, id: id))
        return edges.count - 1
    }

    /// Adds a route. Peer routes leave `alternateOf` nil; an alternate names
    /// the index of its parent route. A group (role `.group`) has no entries;
    /// `partOf` names the route a section divides, or a group. Entries are
    /// checked when the network is written.
    @discardableResult
    public func addRoute(name: String, entries: [RouteEntry], alternateOf: Int? = nil,
                         tags: Tags = [], id: UInt64? = nil, role: RouteRole = .none, partOf: Int? = nil) -> Int
    {
        routes.append(Route(name: name, entries: entries, alternateOf: alternateOf, tags: tags, id: id,
                            role: role, partOf: partOf))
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

    /// Checks everything that would make the written file invalid. Messages
    /// name the object and are meant to be shown to the user.
    public func check(options: WriteOptions = WriteOptions()) throws {
        try check(options, routesMustConnect: true)
    }

    func check(_ options: WriteOptions, routesMustConnect: Bool) throws {
        guard !edges.isEmpty else { throw TVRError("the network has no edges") }
        guard edges.count <= 1 << 30 else { throw TVRError("a file can hold at most 2^30 edges") }
        guard (2 ... TVRFormat.maxChunkVertices).contains(options.maxChunkVertices) else {
            throw TVRError("chunk size must be 2 to \(TVRFormat.maxChunkVertices) vertices, not \(options.maxChunkVertices)")
        }
        guard options.simplifyMeters.isFinite, options.simplifyMeters >= 0, options.simplifyMeters < 4_000_000 else {
            throw TVRError("the level-0 tolerance must be 0 meters or more, not \(options.simplifyMeters)")
        }
        var previous = 0.0
        for t in options.levelTolerances {
            guard t.isFinite, t > previous, t < 4_000_000 else {
                throw TVRError("level tolerances must be positive and increasing, not \(options.levelTolerances)")
            }
            previous = t
        }
        guard options.ascentThreshold.isFinite, options.ascentThreshold >= 0 else {
            throw TVRError("the ascent threshold must be 0 meters or more, not \(options.ascentThreshold)")
        }

        func checkIDs(_ ids: [UInt64?], _ kind: String) throws {
            var seen: [UInt64: Int] = [:]
            for (i, id) in ids.enumerated() {
                guard let id else { continue }
                guard id != 0 else { throw TVRError("\(kind) \(i): the id must not be 0") }
                if let j = seen.updateValue(i, forKey: id) {
                    throw TVRError("\(kind)s \(j) and \(i) have the same id \(String(id, radix: 16))")
                }
            }
        }
        try checkIDs(nodes.map(\.id), "node")
        try checkIDs(edges.map(\.id), "edge")
        try checkIDs(routes.map(\.id), "route")

        func checkTags(_ tags: Tags, _ owner: @autoclosure () -> String) throws {
            var keys = Set<String>()
            for (k, _) in tags {
                guard !k.isEmpty else { throw TVRError("\(owner()): a tag has an empty key") }
                guard keys.insert(k).inserted else { throw TVRError("\(owner()): tag \"\(k)\" appears twice") }
            }
        }
        try checkTags(fileTags, "file")
        for (i, n) in nodes.enumerated() { try checkTags(n.tags, "node \(i)") }
        for (i, e) in edges.enumerated() { try checkTags(e.tags, "edge \(i)") }

        // Readers reject latitudes beyond the poles (SPEC.md 4.9), so the writer does too.
        // `addLine` does not check its points, and an edited or generated line can drift.
        let maxLatitude = 90 * gridUnits
        for (i, e) in edges.enumerated() {
            if let p = e.points.first(where: { abs(Int64($0.y)) > maxLatitude }) {
                let label = e.name.isEmpty ? "edge \(i)" : "edge \(i) \"\(e.name)\""
                throw TVRError("\(label): latitude \(Double(p.y) / cs) is beyond the pole (at most 90 degrees)")
            }
        }

        for (ri, r) in routes.enumerated() {
            let label = r.name.isEmpty ? "route \(ri)" : "route \(ri) \"\(r.name)\""
            try checkTags(r.tags, label)
            if r.role == .group {
                guard r.entries.isEmpty else { throw TVRError("\(label) is a group and cannot have edges of its own") }
            } else {
                guard !r.entries.isEmpty else { throw TVRError("\(label) has no edges") }
                guard !r.entries[0].gapBefore else { throw TVRError("\(label): the first edge cannot have a gap before it") }
            }
            var previousEnd: Int?
            for entry in r.entries {
                guard edges.indices.contains(entry.edge) else {
                    throw TVRError("\(label): edge \(entry.edge) does not exist")
                }
                let e = edges[entry.edge]
                let (s, t) = entry.reversed ? (e.endNode, e.startNode) : (e.startNode, e.endNode)
                if routesMustConnect, let p = previousEnd, p != s, !entry.gapBefore {
                    throw TVRError("\(label): edge \(entry.edge) does not start where the edge before it ends")
                }
                previousEnd = t
            }
            for (link, what) in [(\Route.alternateOf, "alternate of"), (\Route.partOf, "part of")] {
                var seen: Set<Int> = [ri]
                var k = ri
                while let next = routes[k][keyPath: link] {
                    guard routes.indices.contains(next) else {
                        throw TVRError("\(label): \(what) route \(next), which does not exist")
                    }
                    guard seen.insert(next).inserted else {
                        throw TVRError(what == "alternate of"
                            ? "\(label): alternates form a cycle (a route is an alternate of itself)"
                            : "\(label): parts form a cycle (a route is part of itself)")
                    }
                    k = next
                }
            }
        }
    }

    public func serialize(options: WriteOptions = WriteOptions()) throws -> Data {
        try serialize(options, routesMustConnect: true)
    }

    func serialize(_ options: WriteOptions, routesMustConnect: Bool) throws -> Data {
        try check(options, routesMustConnect: routesMustConnect)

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
        // Given ids are kept (SPEC.md 8.3); derived ones avoid them.
        var takenNodes = Set(nodes.compactMap(\.id))
        var takenEdges = Set(edges.compactMap(\.id))
        var takenRoutes = Set(routes.compactMap(\.id))
        let nodeIDs: [UInt64] = nodes.map { n in
            if let id = n.id { return id }
            var h = StableIDHasher()
            h.update(Array("node".utf8))
            var w = ByteWriter()
            w.i32(n.position.x)
            w.i32(n.position.y)
            h.update(w.bytes)
            return StableIDHasher.unique(h.finalize(), taken: &takenNodes)
        }
        var edgeIDs: [UInt64] = []
        var edgeAscent: [(UInt32, UInt32)] = []
        for e in edges {
            if let id = e.id {
                edgeIDs.append(id)
            } else {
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
            }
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
            nodeTable.i32(n.position.x)
            nodeTable.i32(n.position.y)
            nodeTable.i32(n.position.z)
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
                entries.append(UInt32(entry.edge) << 2 | (entry.gapBefore ? 2 : 0) | (entry.reversed ? 1 : 0))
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
                w.bytes.append((entry.gapBefore ? 2 : 0) | (entry.reversed ? 1 : 0))
            }
            h.update(w.bytes)
            let rid = r.id ?? StableIDHasher.unique(h.finalize(), taken: &takenRoutes)
            routeTable.u64(rid)
            routeTable.u32(sidx(r.name))
            routeTable.u32(r.role.rawValue)
            routeTable.u32(r.alternateOf.map { UInt32($0 + 1) } ?? 0)
            routeTable.u32(UInt32(first))
            routeTable.u32(UInt32(r.entries.count))
            routeTable.u32(r.partOf.map { UInt32($0 + 1) } ?? 0)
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
        for (ni, n) in nodes.enumerated() {
            for (k, v) in n.tags { tagRows.append((1, UInt32(ni), sidx(k), sidx(v))) }
        }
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
