import Foundation

// Loading a file for editing, splitting edges, and junctions with the paths of
// a map (SPEC.md 4.2 and 8.5).

public extension TrailNetwork {
    /// Loads the trail of a file for editing: nodes, edges (full detail),
    /// routes and tags with their ids. Writing it with `file.writeOptions`
    /// gives the trail sections of the file again. A map is not loaded.
    convenience init(file: TVRFile) throws {
        try self.init(coordinatePrecision: file.coordinatePrecision, elevationPrecision: file.elevationPrecision,
                      hasElevation: file.hasElevation)
        for t in file.tags(.file) { setFileTag(t.key, t.value) }
        for (i, n) in file.nodes.enumerated() {
            let (lon, lat) = file.degrees(n.point)
            try addNode((lon, lat, file.elevation(n.point)), id: n.id, tags: file.tags(.node, index: i))
        }
        for (i, e) in file.edges.enumerated() {
            edges.append(Edge(startNode: e.startNode, endNode: e.endNode, name: file.string(e.name),
                              points: try file.vertices(edge: i, level: 0), tags: file.tags(.edge, index: i), id: e.id))
        }
        for (i, r) in file.routes.enumerated() {
            routes.append(Route(name: file.string(r.name), entries: Array(file.entries(route: i)),
                                alternateOf: r.alternateOf, tags: file.tags(.route, index: i), id: r.id, role: r.role,
                                partOf: r.partOf))
        }
    }

    /// Splits an edge at a vertex (1 to count - 2) that becomes the given
    /// node. The first part keeps the edge's index, the second part is added
    /// at the end; routes walk both parts. Both parts get new ids derived
    /// from their geometry. Returns the index of the second part.
    @discardableResult
    func splitEdge(_ edge: Int, atVertex k: Int, node: Int) -> Int {
        let e = edges[edge]
        precondition(k > 0 && k < e.points.count - 1, "split vertex must be inside the edge")
        var second = e
        second.startNode = node
        second.points = Array(e.points[k...])
        second.points[0] = nodes[node].position
        second.id = nil
        edges[edge].points = Array(e.points[...k])
        edges[edge].points[k] = nodes[node].position
        edges[edge].endNode = node
        edges[edge].id = nil
        edges.append(second)
        let added = edges.count - 1
        for r in routes.indices {
            var entries: [RouteEntry] = []
            for entry in routes[r].entries {
                if entry.edge != edge {
                    entries.append(entry)
                } else if !entry.reversed {
                    entries.append(entry)
                    entries.append(RouteEntry(edge: added))
                } else {
                    entries.append(RouteEntry(edge: added, reversed: true, gapBefore: entry.gapBefore))
                    entries.append(RouteEntry(edge: edge, reversed: true))
                }
            }
            routes[r].entries = entries
        }
        return added
    }
}

// MARK: - Junctions with side paths

/// A path or road of a map that may meet the trail.
public struct SidePath {
    public var name: String
    public var points: [(longitude: Double, latitude: Double)]
    public init(name: String, points: [(longitude: Double, latitude: Double)]) {
        self.name = name
        self.points = points
    }
}

/// A node where side paths meet the trail.
public struct TrailJunction: Hashable {
    public var node: Int
    /// Names of the side paths, without empty ones.
    public var names: [String]
    /// The trail was split for this junction (false: an existing node was tagged).
    public var split: Bool
}

public extension MapData {
    /// Every line of a path or road class (codes 200 to 219, SPEC.md
    /// Appendix A) in the line layers, one per part.
    var sidePaths: [SidePath] {
        var out: [SidePath] = []
        for layer in layers where layer.kind == .lines {
            for f in layer.features {
                guard layer.classes.indices.contains(f.classIndex) else { continue }
                let code = layer.classes[f.classIndex].code
                guard (200 ..< 220).contains(code) else { continue }
                for part in f.parts where part.count >= 2 { out.append(SidePath(name: f.name, points: part)) }
            }
        }
        return out
    }
}

public extension TrailNetwork {
    /// Junctions are this far apart at least; closer ones are merged.
    static let junctionSpacing = 40.0
    /// A junction this close to a node along the trail goes onto the node.
    static let junctionNodeSnap = 10.0

    /// Makes the places where side paths meet or cross the trail into
    /// nodes, tagged `junction=yes` and `branch=<names>` (SPEC.md 4.2, 8.5).
    ///
    /// A path counts where one of its ends lies within `meters` of the trail
    /// or where it crosses the trail. A path that runs within 20 m of the
    /// trail for more than 60 % of its length is the trail itself and is
    /// skipped. Junctions closer than 40 m are merged. The trail edge is
    /// split at the junction, unless a node is within 10 m along the trail;
    /// then that node is tagged.
    @discardableResult
    func addJunctions(_ paths: [SidePath], within meters: Double = 25) throws -> [TrailJunction] {
        guard meters > 0, !paths.isEmpty, !edges.isEmpty else { return [] }
        let index = SegmentIndex(self, margin: max(meters, 20) + 5)

        // Candidates in path order: ends near the trail, then crossings.
        var candidates: [(position: SegmentIndex.Hit, name: String)] = []
        for path in paths where path.points.count >= 2 {
            let pts = path.points
            var total = 0.0, along = 0.0
            for k in 1 ..< pts.count {
                let length = SegmentIndex.meters(pts[k - 1], pts[k])
                total += length
                let n = max(1, Int((length / 5).rounded(.up)))
                for s in 0 ..< n {
                    let t = (Double(s) + 0.5) / Double(n)
                    let p = (longitude: pts[k - 1].longitude + t * (pts[k].longitude - pts[k - 1].longitude),
                             latitude: pts[k - 1].latitude + t * (pts[k].latitude - pts[k - 1].latitude))
                    if let h = index.nearest(p), h.distance <= 20 { along += length / Double(n) }
                }
            }
            if total == 0 || along > 0.6 * total { continue } // the trail itself
            for end in [pts[0], pts[pts.count - 1]] {
                if let h = index.nearest(end), h.distance <= meters { candidates.append((h, path.name)) }
            }
            for k in 1 ..< pts.count {
                for h in index.crossings(pts[k - 1], pts[k]) { candidates.append((h, path.name)) }
            }
        }

        // Merge candidates closer than 40 m.
        var clusters: [(position: SegmentIndex.Hit, names: [String])] = []
        for c in candidates {
            if let i = clusters.firstIndex(where: {
                SegmentIndex.meters($0.position.point, c.position.point) < Self.junctionSpacing
            }) {
                if !c.name.isEmpty, !clusters[i].names.contains(c.name) { clusters[i].names.append(c.name) }
            } else {
                clusters.append((c.position, c.name.isEmpty ? [] : [c.name]))
            }
        }

        // Split each edge from its end, so earlier vertex indices stay valid.
        let order = clusters.indices.sorted {
            let a = clusters[$0].position, b = clusters[$1].position
            return (a.edge, -a.segment, -a.t, $0) < (b.edge, -b.segment, -b.t, $1)
        }
        var result: [TrailJunction?] = Array(repeating: nil, count: clusters.count)
        for (n, ci) in order.enumerated() {
            let h = clusters[ci].position
            let (node, split, inserted) = try junctionNode(edge: h.edge, segment: h.segment, t: h.t)
            tagJunction(node, names: clusters[ci].names)
            result[ci] = TrailJunction(node: node, names: clusters[ci].names, split: split)
            if inserted { // the segment now ends at the new vertex
                for cj in order[(n + 1)...] where clusters[cj].position.edge == h.edge
                    && clusters[cj].position.segment == h.segment {
                    clusters[cj].position.t /= h.t
                }
            }
        }
        // One entry per node, in the order the junctions were found.
        var seen = Set<Int>()
        var out: [TrailJunction] = []
        for case let j? in result where seen.insert(j.node).inserted { out.append(j) }
        return out
    }

    /// The node for a junction at `t` on segment `segment` of an edge:
    /// an existing node within 10 m along the trail, else a new node where
    /// the edge is split.
    private func junctionNode(edge: Int, segment: Int, t: Double) throws -> (node: Int, split: Bool, inserted: Bool) {
        let pts = edges[edge].points
        func degrees(_ p: GridPoint) -> (longitude: Double, latitude: Double) {
            (Double(p.x) / cs, Double(p.y) / cs)
        }
        var before = 0.0
        for k in 0 ..< segment { before += SegmentIndex.meters(degrees(pts[k]), degrees(pts[k + 1])) }
        let segmentLength = SegmentIndex.meters(degrees(pts[segment]), degrees(pts[segment + 1]))
        var after = 0.0
        for k in segment + 1 ..< pts.count - 1 { after += SegmentIndex.meters(degrees(pts[k]), degrees(pts[k + 1])) }
        let fromStart = before + t * segmentLength, toEnd = after + (1 - t) * segmentLength
        if fromStart <= Self.junctionNodeSnap, fromStart <= toEnd { return (edges[edge].startNode, false, false) }
        if toEnd <= Self.junctionNodeSnap { return (edges[edge].endNode, false, false) }

        // The split vertex: an existing one within 2 m, else a new one.
        var k: Int
        var inserted = false
        if t * segmentLength <= 2 {
            k = segment
        } else if (1 - t) * segmentLength <= 2 {
            k = segment + 1
        } else {
            let a = pts[segment], b = pts[segment + 1]
            let v = GridPoint(x: Int32(roundHalfUp(Double(a.x) + t * (Double(b.x) - Double(a.x)))),
                              y: Int32(roundHalfUp(Double(a.y) + t * (Double(b.y) - Double(a.y)))),
                              z: Int32(roundHalfUp(Double(a.z) + t * (Double(b.z) - Double(a.z)))))
            if v.sameHorizontal(a) {
                k = segment
            } else if v.sameHorizontal(b) {
                k = segment + 1
            } else {
                edges[edge].points.insert(v, at: segment + 1)
                k = segment + 1
                inserted = true
            }
        }
        let v = edges[edge].points[k]
        if let existing = nodes.firstIndex(where: { $0.position.sameHorizontal(v) }) {
            // The trail passes through another node here.
            splitEdge(edge, atVertex: k, node: existing)
            return (existing, true, inserted)
        }
        let node = try addNode((Double(v.x) / cs, Double(v.y) / cs, hasElevation ? Double(v.z) / zs : nil))
        splitEdge(edge, atVertex: k, node: node)
        return (node, true, inserted)
    }

    private func tagJunction(_ node: Int, names: [String]) {
        var tags = nodes[node].tags
        if !tags.contains(where: { $0.key == "junction" }) { tags.append((key: "junction", value: "yes")) }
        if !names.isEmpty {
            if let i = tags.firstIndex(where: { $0.key == "branch" }) {
                var all = tags[i].value.split(separator: ";").map(String.init)
                for n in names where !all.contains(n) { all.append(n) }
                tags[i].value = all.joined(separator: ";")
            } else {
                tags.append((key: "branch", value: names.joined(separator: ";")))
            }
        }
        nodes[node].tags = tags
    }
}

// MARK: - Nearest trail segments

/// The level-0 segments of a network in a grid of cells, for nearest-point
/// and crossing queries in a local metric frame.
struct SegmentIndex {
    typealias LonLat = (longitude: Double, latitude: Double)

    struct Hit {
        var edge: Int
        var segment: Int
        /// Position on the segment, 0 to 1.
        var t: Double
        var point: LonLat
        var distance: Double
    }

    static let cell = 0.01 // degrees
    private var segments: [(edge: Int, segment: Int, a: LonLat, b: LonLat)] = []
    private var cells: [Int64: [Int]] = [:]

    static func key(_ cx: Int, _ cy: Int) -> Int64 { Int64(cx) << 32 | Int64(UInt32(bitPattern: Int32(truncatingIfNeeded: cy))) }

    static func cellOf(_ v: Double) -> Int { Int((v / cell).rounded(.down)) }

    /// Distance in meters between two nearby points.
    static func meters(_ p: LonLat, _ q: LonLat) -> Double {
        let kx = 111_319.49 * cos((p.latitude + q.latitude) / 2 * (Double.pi / 180)), ky = 110_946.26
        let dx = (q.longitude - p.longitude) * kx, dy = (q.latitude - p.latitude) * ky
        return (dx * dx + dy * dy).squareRoot()
    }

    init(_ net: TrailNetwork, margin: Double) {
        for (ei, e) in net.edges.enumerated() {
            for k in 0 ..< e.points.count - 1 {
                let a = (longitude: Double(e.points[k].x) / net.cs, latitude: Double(e.points[k].y) / net.cs)
                let b = (longitude: Double(e.points[k + 1].x) / net.cs, latitude: Double(e.points[k + 1].y) / net.cs)
                segments.append((ei, k, a, b))
                let lat = max(abs(a.latitude), abs(b.latitude))
                let mx = margin / (111_319.49 * max(cos(min(lat, 89) * (Double.pi / 180)), 0.01)), my = margin / 110_946.26
                for cx in Self.cellOf(min(a.longitude, b.longitude) - mx) ... Self.cellOf(max(a.longitude, b.longitude) + mx) {
                    for cy in Self.cellOf(min(a.latitude, b.latitude) - my) ... Self.cellOf(max(a.latitude, b.latitude) + my) {
                        cells[Self.key(cx, cy), default: []].append(segments.count - 1)
                    }
                }
            }
        }
    }

    /// The nearest trail point within the margin, if any.
    func nearest(_ p: LonLat) -> Hit? {
        guard let list = cells[Self.key(Self.cellOf(p.longitude), Self.cellOf(p.latitude))] else { return nil }
        let kx = 111_319.49 * cos(p.latitude * (Double.pi / 180)), ky = 110_946.26
        var best: Hit?
        for si in list {
            let s = segments[si]
            let ax = (s.a.longitude - p.longitude) * kx, ay = (s.a.latitude - p.latitude) * ky
            let dx = (s.b.longitude - s.a.longitude) * kx, dy = (s.b.latitude - s.a.latitude) * ky
            let l2 = dx * dx + dy * dy
            let t = l2 == 0 ? 0 : max(0, min(1, -(ax * dx + ay * dy) / l2))
            let ex = ax + t * dx, ey = ay + t * dy
            let d = (ex * ex + ey * ey).squareRoot()
            if best == nil || d < best!.distance {
                let point = (longitude: s.a.longitude + t * (s.b.longitude - s.a.longitude),
                             latitude: s.a.latitude + t * (s.b.latitude - s.a.latitude))
                best = Hit(edge: s.edge, segment: s.segment, t: t, point: point, distance: d)
            }
        }
        return best
    }

    /// Trail points where the segment from `p` to `q` crosses the trail.
    func crossings(_ p: LonLat, _ q: LonLat) -> [Hit] {
        var candidates = Set<Int>()
        for cx in Self.cellOf(min(p.longitude, q.longitude)) ... Self.cellOf(max(p.longitude, q.longitude)) {
            for cy in Self.cellOf(min(p.latitude, q.latitude)) ... Self.cellOf(max(p.latitude, q.latitude)) {
                for si in cells[Self.key(cx, cy)] ?? [] { candidates.insert(si) }
            }
        }
        let kx = 111_319.49 * cos(p.latitude * (Double.pi / 180)), ky = 110_946.26
        let rx = (q.longitude - p.longitude) * kx, ry = (q.latitude - p.latitude) * ky
        var hits: [Hit] = []
        for si in candidates.sorted() {
            let s = segments[si]
            let ax = (s.a.longitude - p.longitude) * kx, ay = (s.a.latitude - p.latitude) * ky
            let sx = (s.b.longitude - s.a.longitude) * kx, sy = (s.b.latitude - s.a.latitude) * ky
            let denom = rx * sy - ry * sx
            guard denom != 0 else { continue } // parallel
            let u = (ax * ry - ay * rx) / denom // along the trail segment
            let v = (ax * sy - ay * sx) / denom // along the path segment
            guard u >= 0, u <= 1, v >= 0, v <= 1 else { continue }
            let point = (longitude: s.a.longitude + u * (s.b.longitude - s.a.longitude),
                         latitude: s.a.latitude + u * (s.b.latitude - s.a.latitude))
            hits.append(Hit(edge: s.edge, segment: s.segment, t: u, point: point, distance: 0))
        }
        return hits
    }
}

public extension TVRFile {
    /// Write options that give this file's levels of detail and chunk size
    /// again, for example after loading it with `TrailNetwork(file:)`.
    var writeOptions: TrailNetwork.WriteOptions {
        var o = TrailNetwork.WriteOptions()
        o.simplifyMeters = Double(levels[0].toleranceMM) / 1000
        o.levelTolerances = levels.dropFirst().map { Double($0.toleranceMM) / 1000 }
        let largest = levels[0].chunkRange.map { chunks[$0].vertexCount }.max() ?? 2
        o.maxChunkVertices = max(o.maxChunkVertices, largest)
        return o
    }
}
