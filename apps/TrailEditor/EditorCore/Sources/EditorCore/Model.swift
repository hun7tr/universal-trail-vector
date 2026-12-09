import Foundation

/// A geographic position. Longitude and latitude in degrees (WGS 84),
/// elevation in meters, `nil` when unknown.
public struct Coordinate: Hashable, Codable, Sendable {
    public var lon: Double
    public var lat: Double
    public var ele: Double?

    public init(lon: Double, lat: Double, ele: Double? = nil) {
        self.lon = lon
        self.lat = lat
        self.ele = ele
    }

    /// Same horizontal position, ignoring elevation.
    public func sameHorizontal(_ o: Coordinate) -> Bool { lon == o.lon && lat == o.lat }
}

/// Stable 64-bit ids (SPEC.md 8.3). Never 0.
public typealias TrailID = UInt64

public enum TrailIDs {
    /// A new random non-zero id that is not in `taken`.
    public static func random(avoiding taken: Set<TrailID> = []) -> TrailID {
        var rng = SystemRandomNumberGenerator()
        while true {
            let v = rng.next() as UInt64
            if v != 0 && !taken.contains(v) { return v }
        }
    }
}

/// A point where the trail starts, ends or branches (SPEC.md 1.1).
public struct TrailNode: Identifiable, Hashable, Sendable {
    public var id: TrailID
    public var coord: Coordinate
    public var tags: [String: String]

    public init(id: TrailID, coord: Coordinate, tags: [String: String] = [:]) {
        self.id = id
        self.coord = coord
        self.tags = tags
    }
}

/// A piece of trail between two nodes. `points` is the full-detail
/// (level 0) geometry, including both end points, which always equal the
/// coordinates of the start and end node.
public struct TrailEdge: Identifiable, Hashable, Sendable {
    public var id: TrailID
    public var start: TrailID
    public var end: TrailID
    public var name: String
    public var points: [Coordinate]
    public var tags: [String: String]

    public init(id: TrailID, start: TrailID, end: TrailID, name: String = "",
                points: [Coordinate], tags: [String: String] = [:]) {
        self.id = id
        self.start = start
        self.end = end
        self.name = name
        self.points = points
        self.tags = tags
    }
}

/// One step of a route: an edge, walked forwards or backwards.
public struct RouteEntry: Hashable, Sendable {
    public var edge: TrailID
    public var reversed: Bool
    /// The route does not continue where the previous entry ended: the source
    /// has a hole there (SPEC.md 4.5). Never set on the first entry.
    public var gapBefore: Bool

    public init(edge: TrailID, reversed: Bool = false, gapBefore: Bool = false) {
        self.edge = edge
        self.reversed = reversed
        self.gapBefore = gapBefore
    }
}

/// What a route is (SPEC.md 1.3, 4.6). Raw values are the file's.
public enum TrailRouteRole: UInt32, CaseIterable, Hashable, Sendable {
    case none = 0, main, detour, terminus, access, section, group

    /// German label for the editor.
    public var label: String {
        switch self {
        case .none: return "Nicht angegeben"
        case .main: return "Hauptroute"
        case .detour: return "Umweg (kehrt zurück)"
        case .terminus: return "Anderer Start oder anderes Ziel"
        case .access: return "Zugang"
        case .section: return "Etappe oder Teilstück"
        case .group: return "Gruppe"
        }
    }
}

/// A named walk through the network (SPEC.md 1.1, 4.6).
public struct TrailRoute: Identifiable, Hashable, Sendable {
    public var id: TrailID
    public var name: String
    /// Edges in walking order; empty for a group.
    public var entries: [RouteEntry]
    /// The parent route if this route is an alternate (SPEC.md 1.2).
    public var alternateOf: TrailID?
    public var tags: [String: String]
    public var role: TrailRouteRole
    /// The route a section divides, or the group this route belongs to.
    public var partOf: TrailID?

    public init(id: TrailID, name: String, entries: [RouteEntry], alternateOf: TrailID? = nil,
                tags: [String: String] = [:], role: TrailRouteRole = .none, partOf: TrailID? = nil) {
        self.id = id
        self.name = name
        self.entries = entries
        self.alternateOf = alternateOf
        self.tags = tags
        self.role = role
        self.partOf = partOf
    }
}

/// The editable trail network. Value type: every edit produces a new value,
/// which makes undo a matter of keeping the old one.
public struct TrailNetwork: Hashable, Sendable {
    public var nodes: [TrailNode]
    public var edges: [TrailEdge]
    public var routes: [TrailRoute]
    /// File tags such as `name`, `attribution`, `license` (SPEC.md 4.2).
    public var tags: [String: String]

    public init(nodes: [TrailNode] = [], edges: [TrailEdge] = [], routes: [TrailRoute] = [],
                tags: [String: String] = [:]) {
        self.nodes = nodes
        self.edges = edges
        self.routes = routes
        self.tags = tags
    }

    public var isEmpty: Bool { edges.isEmpty }

    /// True if every vertex has an elevation.
    public var hasElevation: Bool {
        !edges.isEmpty && edges.allSatisfy { $0.points.allSatisfy { $0.ele != nil } }
    }

    public var vertexCount: Int { edges.reduce(0) { $0 + $1.points.count } }

    public var name: String {
        get { tags["name"] ?? "" }
        set { tags["name"] = newValue.isEmpty ? nil : newValue }
    }

    // MARK: Lookup

    public func nodeIndex(_ id: TrailID) -> Int? { nodes.firstIndex { $0.id == id } }
    public func edgeIndex(_ id: TrailID) -> Int? { edges.firstIndex { $0.id == id } }
    public func routeIndex(_ id: TrailID) -> Int? { routes.firstIndex { $0.id == id } }

    public func node(_ id: TrailID) -> TrailNode? { nodeIndex(id).map { nodes[$0] } }
    public func edge(_ id: TrailID) -> TrailEdge? { edgeIndex(id).map { edges[$0] } }
    public func route(_ id: TrailID) -> TrailRoute? { routeIndex(id).map { routes[$0] } }

    /// Edges that start or end at a node.
    public func edges(at node: TrailID) -> [TrailEdge] {
        edges.filter { $0.start == node || $0.end == node }
    }

    /// Number of edge ends at a node (a loop counts twice).
    public func degree(of node: TrailID) -> Int {
        edges.reduce(0) { $0 + ($1.start == node ? 1 : 0) + ($1.end == node ? 1 : 0) }
    }

    /// Routes that use an edge.
    public func routes(using edge: TrailID) -> [TrailRoute] {
        routes.filter { $0.entries.contains { $0.edge == edge } }
    }

    /// Ids already used by nodes, edges or routes, for creating new ones.
    public var allIDs: Set<TrailID> {
        Set(nodes.map(\.id)).union(edges.map(\.id)).union(routes.map(\.id))
    }

    /// The route's vertices in walking direction (level 0). Pieces separated
    /// by gaps follow each other directly; use `pieces(of:)` to keep them apart.
    public func points(of route: TrailRoute) -> [Coordinate] {
        pieces(of: route).flatMap { $0 }
    }

    /// The route's vertices in walking direction, one list per piece between gaps.
    public func pieces(of route: TrailRoute) -> [[Coordinate]] {
        var out: [[Coordinate]] = []
        for entry in route.entries {
            guard let e = edge(entry.edge) else { continue }
            let pts = entry.reversed ? Array(e.points.reversed()) : e.points
            if out.isEmpty || entry.gapBefore {
                out.append(pts)
            } else {
                out[out.count - 1] += pts.dropFirst()
            }
        }
        return out
    }

    /// Bounding box of all vertices, or nil for an empty network.
    public var bounds: GeoBounds? {
        GeoBounds(edges.lazy.flatMap(\.points))
    }

    /// Checks the rules the file format needs: edges end at their nodes,
    /// routes connect, alternates do not form cycles. Returns problems in German,
    /// for display in the editor; empty if the network can be written.
    public func problems() -> [String] {
        var out: [String] = []
        let nodeIDs = Set(nodes.map(\.id))
        for e in edges {
            let label = e.name.isEmpty ? "Abschnitt \(String(e.id, radix: 16))" : "Abschnitt „\(e.name)“"
            if e.points.count < 2 { out.append("\(label) hat weniger als 2 Punkte.") }
            guard nodeIDs.contains(e.start), nodeIDs.contains(e.end) else {
                out.append("\(label) verweist auf einen fehlenden Knoten.")
                continue
            }
            if let s = node(e.start), let f = e.points.first, !s.coord.sameHorizontal(f) {
                out.append("\(label) beginnt nicht an seinem Knoten.")
            }
            if let t = node(e.end), let l = e.points.last, !t.coord.sameHorizontal(l) {
                out.append("\(label) endet nicht an seinem Knoten.")
            }
        }
        for r in routes {
            let label = "Route „\(r.name)“"
            if r.role == .group {
                if !r.entries.isEmpty { out.append("\(label) ist eine Gruppe und kann keine eigenen Abschnitte haben.") }
            } else if r.entries.isEmpty {
                out.append("\(label) ist leer.")
                continue
            } else if r.entries[0].gapBefore {
                out.append("\(label) beginnt mit einer Lücke.")
            }
            var prevEnd: TrailID?
            for entry in r.entries {
                guard let e = edge(entry.edge) else {
                    out.append("\(label) verweist auf einen fehlenden Abschnitt.")
                    break
                }
                let (s, t) = entry.reversed ? (e.end, e.start) : (e.start, e.end)
                if let p = prevEnd, p != s, !entry.gapBefore {
                    out.append("\(label) ist nicht zusammenhängend.")
                    break
                }
                prevEnd = t
            }
            for (link, words) in [(\TrailRoute.alternateOf, ("Alternativen bilden einen Kreis", "ist Alternative einer fehlenden Route")),
                                  (\TrailRoute.partOf, ("Teile bilden einen Kreis", "ist Teil einer fehlenden Route"))] {
                var seen: Set<TrailID> = [r.id]
                var cur = r[keyPath: link]
                while let c = cur {
                    if seen.contains(c) { out.append("\(label): \(words.0)."); break }
                    seen.insert(c)
                    guard let parent = route(c) else {
                        out.append("\(label) \(words.1).")
                        break
                    }
                    cur = parent[keyPath: link]
                }
            }
        }
        return out
    }
}

/// A longitude/latitude box in degrees.
public struct GeoBounds: Hashable, Sendable {
    public var minLon: Double
    public var minLat: Double
    public var maxLon: Double
    public var maxLat: Double

    public init(minLon: Double, minLat: Double, maxLon: Double, maxLat: Double) {
        self.minLon = minLon
        self.minLat = minLat
        self.maxLon = maxLon
        self.maxLat = maxLat
    }

    public init?<S: Sequence>(_ coords: S) where S.Element == Coordinate {
        var it = coords.makeIterator()
        guard let first = it.next() else { return nil }
        var b = GeoBounds(minLon: first.lon, minLat: first.lat, maxLon: first.lon, maxLat: first.lat)
        while let c = it.next() {
            b.minLon = min(b.minLon, c.lon)
            b.maxLon = max(b.maxLon, c.lon)
            b.minLat = min(b.minLat, c.lat)
            b.maxLat = max(b.maxLat, c.lat)
        }
        self = b
    }

    public var center: Coordinate { Coordinate(lon: (minLon + maxLon) / 2, lat: (minLat + maxLat) / 2) }
}
