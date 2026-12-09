import Foundation

/// Edit operations. Each one keeps the network writable: edges end at their
/// nodes and routes stay connected. Operations that cannot do that throw a
/// `TrailFileError` with a message for the user and leave the network as it was.
extension TrailNetwork {
    // MARK: Ids

    mutating func newID() -> TrailID { TrailIDs.random(avoiding: allIDs) }

    private func edgeIdx(_ id: TrailID) throws -> Int {
        guard let i = edgeIndex(id) else { throw TrailFileError("Abschnitt nicht gefunden.") }
        return i
    }

    private func routeIdx(_ id: TrailID) throws -> Int {
        guard let i = routeIndex(id) else { throw TrailFileError("Route nicht gefunden.") }
        return i
    }

    // MARK: Vertices

    /// Moves a vertex. Moving the first or last vertex moves the node, and with
    /// it the ends of all edges at that node. Without a new elevation the old one is kept.
    public mutating func moveVertex(edge: TrailID, index: Int, to c: Coordinate) throws {
        let ei = try edgeIdx(edge)
        let e = edges[ei]
        guard e.points.indices.contains(index) else { throw TrailFileError("Punkt nicht gefunden.") }
        if index == 0 { return try moveNode(e.start, to: c) }
        if index == e.points.count - 1 { return try moveNode(e.end, to: c) }
        var p = c
        if p.ele == nil { p.ele = e.points[index].ele }
        edges[ei].points[index] = p
    }

    public mutating func moveNode(_ id: TrailID, to c: Coordinate) throws {
        guard let ni = nodeIndex(id) else { throw TrailFileError("Knoten nicht gefunden.") }
        var p = c
        if p.ele == nil { p.ele = nodes[ni].coord.ele }
        nodes[ni].coord = p
        for i in edges.indices {
            if edges[i].start == id { edges[i].points[0] = p }
            if edges[i].end == id { edges[i].points[edges[i].points.count - 1] = p }
        }
    }

    /// Deletes an inner vertex.
    public mutating func deleteVertex(edge: TrailID, index: Int) throws {
        let ei = try edgeIdx(edge)
        guard index > 0, index < edges[ei].points.count - 1 else {
            throw TrailFileError("Endpunkte eines Abschnitts können nicht gelöscht werden.")
        }
        edges[ei].points.remove(at: index)
    }

    /// Inserts a vertex after `index`; elevation is interpolated if missing.
    public mutating func insertVertex(edge: TrailID, after index: Int, at c: Coordinate) throws {
        let ei = try edgeIdx(edge)
        let pts = edges[ei].points
        guard index >= 0, index < pts.count - 1 else { throw TrailFileError("Ungültige Position.") }
        var p = c
        if p.ele == nil, let a = pts[index].ele, let b = pts[index + 1].ele { p.ele = (a + b) / 2 }
        edges[ei].points.insert(p, at: index + 1)
    }

    /// The segment of an edge nearest to a coordinate: index of its first
    /// vertex and the distance in meters (planar approximation).
    public func nearestSegment(edge: TrailID, to c: Coordinate) -> (index: Int, meters: Double)? {
        guard let e = self.edge(edge), e.points.count > 1 else { return nil }
        let kx = cos(c.lat * .pi / 180) * 111_319.49, ky = 111_132.95
        var best = (0, Double.infinity)
        for i in 0..<(e.points.count - 1) {
            let a = e.points[i], b = e.points[i + 1]
            let ax = (a.lon - c.lon) * kx, ay = (a.lat - c.lat) * ky
            let bx = (b.lon - c.lon) * kx, by = (b.lat - c.lat) * ky
            let dx = bx - ax, dy = by - ay
            let l2 = dx * dx + dy * dy
            let t = l2 == 0 ? 0 : max(0, min(1, -(ax * dx + ay * dy) / l2))
            let px = ax + t * dx, py = ay + t * dy
            let d = (px * px + py * py).squareRoot()
            if d < best.1 { best = (i, d) }
        }
        return best
    }

    // MARK: Edges

    /// Splits an edge at an inner vertex into two edges with new ids and a new
    /// node. Routes using the edge use both parts. Returns the new edge ids.
    @discardableResult
    public mutating func splitEdge(_ id: TrailID, at index: Int) throws -> (TrailID, TrailID) {
        let ei = try edgeIdx(id)
        let e = edges[ei]
        guard index > 0, index < e.points.count - 1 else {
            throw TrailFileError("Ein Abschnitt kann nur an einem inneren Punkt geteilt werden.")
        }
        let nodeID = newID()
        nodes.append(TrailNode(id: nodeID, coord: e.points[index]))
        let aID = newID()
        var a = TrailEdge(id: aID, start: e.start, end: nodeID, name: e.name, points: Array(e.points[...index]), tags: e.tags)
        edges[ei] = a
        let bID = newID()
        let b = TrailEdge(id: bID, start: nodeID, end: e.end, name: e.name, points: Array(e.points[index...]), tags: e.tags)
        edges.insert(b, at: ei + 1)
        a = edges[ei]
        for ri in routes.indices {
            var out: [RouteEntry] = []
            for entry in routes[ri].entries {
                if entry.edge == id {
                    out += entry.reversed
                        ? [RouteEntry(edge: bID, reversed: true, gapBefore: entry.gapBefore),
                           RouteEntry(edge: a.id, reversed: true)]
                        : [RouteEntry(edge: a.id, gapBefore: entry.gapBefore), RouteEntry(edge: bID)]
                } else {
                    out.append(entry)
                }
            }
            routes[ri].entries = out
        }
        return (aID, bID)
    }

    /// Merges the two edges that meet at a node into one edge with a new id and
    /// removes the node. Fails if a route starts or ends at the node, or if
    /// more or fewer than two edge ends meet there.
    @discardableResult
    public mutating func mergeEdges(at node: TrailID) throws -> TrailID {
        let at = edges.filter { $0.start == node || $0.end == node }
        guard at.count == 2, degree(of: node) == 2 else {
            throw TrailFileError("Zusammenfügen geht nur an einem Knoten, an dem genau zwei Abschnitte enden.")
        }
        // orient: first ends at node, second starts at node
        let flip1 = at[0].end != node, flip2 = at[1].start != node
        let p1 = flip1 ? Array(at[0].points.reversed()) : at[0].points
        let p2 = flip2 ? Array(at[1].points.reversed()) : at[1].points
        let s = flip1 ? at[0].end : at[0].start
        let t = flip2 ? at[1].start : at[1].end
        let mergedID = newID()
        let name = at[0].name == at[1].name || at[1].name.isEmpty ? at[0].name
            : at[0].name.isEmpty ? at[1].name : "\(at[0].name) – \(at[1].name)"
        let merged = TrailEdge(id: mergedID, start: s, end: t, name: name, points: p1 + p2.dropFirst(),
                               tags: at[1].tags.merging(at[0].tags) { a, _ in a })

        var newRoutes = routes
        for ri in newRoutes.indices {
            let entries = newRoutes[ri].entries
            var out: [RouteEntry] = []
            var i = 0
            while i < entries.count {
                let entry = entries[i]
                guard entry.edge == at[0].id || entry.edge == at[1].id else { out.append(entry); i += 1; continue }
                let isFirst = entry.edge == at[0].id
                // walking direction along the merged edge
                let forward = !(entry.reversed != (isFirst ? flip1 : flip2))
                let expectNext = forward == isFirst ? (isFirst ? at[1].id : at[0].id) : nil
                guard let other = expectNext, i + 1 < entries.count, entries[i + 1].edge == other,
                      !entries[i + 1].gapBefore else {
                    throw TrailFileError("Route „\(newRoutes[ri].name)“ beginnt oder endet an diesem Knoten; Zusammenfügen würde sie verändern.")
                }
                let nextFirst = other == at[0].id
                let nextForward = !(entries[i + 1].reversed != (nextFirst ? flip1 : flip2))
                guard nextForward == forward else {
                    throw TrailFileError("Route „\(newRoutes[ri].name)“ kehrt an diesem Knoten um.")
                }
                out.append(RouteEntry(edge: mergedID, reversed: !forward, gapBefore: entry.gapBefore))
                i += 2
            }
            newRoutes[ri].entries = out
        }
        let i0 = try edgeIdx(at[0].id)
        edges[i0] = merged
        edges.removeAll { $0.id == at[1].id }
        nodes.removeAll { $0.id == node }
        routes = newRoutes
        return mergedID
    }

    /// Reverses the stored direction of an edge; routes keep walking the same way.
    public mutating func reverseEdge(_ id: TrailID) throws {
        let ei = try edgeIdx(id)
        let e = edges[ei]
        edges[ei].points.reverse()
        edges[ei].start = e.end
        edges[ei].end = e.start
        for ri in routes.indices {
            for k in routes[ri].entries.indices where routes[ri].entries[k].edge == id {
                routes[ri].entries[k].reversed.toggle()
            }
        }
    }

    /// Deletes an edge. Routes lose it; a route that falls apart is split into
    /// several routes, and routes left empty are removed.
    public mutating func deleteEdge(_ id: TrailID) throws {
        _ = try edgeIdx(id)
        edges.removeAll { $0.id == id }
        var newRoutes: [TrailRoute] = []
        var removed = Set<TrailID>()
        for r in routes {
            guard r.entries.contains(where: { $0.edge == id }) else { newRoutes.append(r); continue }
            var parts: [[RouteEntry]] = [[]]
            for entry in r.entries {
                if entry.edge == id { parts.append([]) } else { parts[parts.count - 1].append(entry) }
            }
            parts = parts.filter { !$0.isEmpty }
            if parts.isEmpty { removed.insert(r.id); continue }
            for (k, part) in parts.enumerated() {
                var copy = r
                copy.entries = part
                copy.entries[0].gapBefore = false
                if k > 0 {
                    copy.id = TrailIDs.random(avoiding: allIDs.union(newRoutes.map(\.id)))
                    copy.name = "\(r.name) (\(k + 1))"
                }
                newRoutes.append(copy)
            }
        }
        for i in newRoutes.indices {
            if newRoutes[i].alternateOf.map(removed.contains) == true { newRoutes[i].alternateOf = nil }
            if newRoutes[i].partOf.map(removed.contains) == true { newRoutes[i].partOf = nil }
        }
        routes = newRoutes
        removeUnusedNodes()
    }

    /// Cuts out the part of an edge between two vertices: the edge is split at
    /// both and the middle piece deleted.
    public mutating func cutSection(edge id: TrailID, from i: Int, to j: Int) throws {
        let lo = min(i, j), hi = max(i, j)
        guard let e = edge(id), hi > lo, lo >= 0, hi < e.points.count else {
            throw TrailFileError("Ungültiger Bereich.")
        }
        var middle = id
        if hi < e.points.count - 1 { middle = try splitEdge(middle, at: hi).0 }
        if lo > 0 { middle = try splitEdge(middle, at: lo).1 }
        try deleteEdge(middle)
    }

    public mutating func renameEdge(_ id: TrailID, to name: String) throws {
        edges[try edgeIdx(id)].name = name
    }

    /// Joins node `a` into node `b`: all edges at `a` now use `b`. This is how
    /// separate lines become a network with branches.
    public mutating func mergeNode(_ a: TrailID, into b: TrailID) throws {
        guard a != b, nodeIndex(a) != nil, let target = node(b) else { throw TrailFileError("Knoten nicht gefunden.") }
        for i in edges.indices {
            if edges[i].start == a { edges[i].start = b; edges[i].points[0] = target.coord }
            if edges[i].end == a { edges[i].end = b; edges[i].points[edges[i].points.count - 1] = target.coord }
            if edges[i].points.count == 2 && edges[i].points[0].sameHorizontal(edges[i].points[1]) {
                throw TrailFileError("Dabei würde ein Abschnitt die Länge null bekommen.")
            }
        }
        nodes.removeAll { $0.id == a }
    }

    /// Simplifies edges with Douglas–Peucker (3D if elevation is present).
    public mutating func simplify(edges ids: Set<TrailID>? = nil, toleranceMeters: Double) {
        let z = hasElevation
        for i in edges.indices where ids?.contains(edges[i].id) ?? true {
            let pts = edges[i].points
            guard pts.count > 2 else { continue }
            let imp = Geodesy.importance(pts, withElevation: z, maxChord: 1000)
            edges[i].points = pts.indices.filter { imp[$0] > toleranceMeters }.map { pts[$0] }
        }
    }

    mutating func removeUnusedNodes() {
        let used = Set(edges.flatMap { [$0.start, $0.end] })
        nodes.removeAll { !used.contains($0.id) }
    }

    // MARK: Routes

    /// Creates a route from one edge.
    @discardableResult
    public mutating func addRoute(name: String, edge: TrailID) throws -> TrailID {
        _ = try edgeIdx(edge)
        let id = newID()
        routes.append(TrailRoute(id: id, name: name, entries: [RouteEntry(edge: edge)]))
        return id
    }

    /// Adds an edge at the end (or start) of a route where it connects,
    /// choosing the direction automatically.
    public mutating func extendRoute(_ routeID: TrailID, with edgeID: TrailID) throws {
        let ri = try routeIdx(routeID)
        guard let e = edge(edgeID) else { throw TrailFileError("Abschnitt nicht gefunden.") }
        let r = routes[ri]
        guard r.role != .group else { throw TrailFileError("Eine Gruppe hat keine eigenen Abschnitte.") }
        func ends(_ entry: RouteEntry) -> (TrailID, TrailID)? {
            guard let x = edge(entry.edge) else { return nil }
            return entry.reversed ? (x.end, x.start) : (x.start, x.end)
        }
        guard let firstEnds = r.entries.first.flatMap(ends), let lastEnds = r.entries.last.flatMap(ends) else {
            routes[ri].entries = [RouteEntry(edge: edgeID)]
            return
        }
        if e.start == lastEnds.1 { routes[ri].entries.append(RouteEntry(edge: edgeID)) }
        else if e.end == lastEnds.1 { routes[ri].entries.append(RouteEntry(edge: edgeID, reversed: true)) }
        else if e.end == firstEnds.0 { routes[ri].entries.insert(RouteEntry(edge: edgeID), at: 0) }
        else if e.start == firstEnds.0 { routes[ri].entries.insert(RouteEntry(edge: edgeID, reversed: true), at: 0) }
        else { throw TrailFileError("Der Abschnitt schließt weder am Anfang noch am Ende der Route an.") }
    }

    /// Removes the first or last entry of a route if it is that edge.
    public mutating func removeFromRouteEnd(_ routeID: TrailID, edge edgeID: TrailID) throws {
        let ri = try routeIdx(routeID)
        if routes[ri].entries.last?.edge == edgeID { routes[ri].entries.removeLast() }
        else if routes[ri].entries.first?.edge == edgeID {
            routes[ri].entries.removeFirst()
            if !routes[ri].entries.isEmpty { routes[ri].entries[0].gapBefore = false }
        }
        else { throw TrailFileError("Nur der erste oder letzte Abschnitt einer Route kann entfernt werden.") }
        if routes[ri].entries.isEmpty, routes[ri].role != .group { try deleteRoute(routeID) }
    }

    public mutating func renameRoute(_ id: TrailID, to name: String) throws {
        routes[try routeIdx(id)].name = name
    }

    /// Makes a route an alternate of another, or a peer route with `nil`.
    public mutating func setAlternate(_ id: TrailID, of parent: TrailID?) throws {
        let ri = try routeIdx(id)
        if let p = parent {
            var cur: TrailID? = p
            while let c = cur {
                if c == id { throw TrailFileError("Eine Route kann keine Alternative ihrer eigenen Alternative sein.") }
                cur = route(c)?.alternateOf
            }
        }
        routes[ri].alternateOf = parent
    }

    /// Sets what a route is (SPEC.md 1.3). Only a route without edges can be a group.
    public mutating func setRole(_ id: TrailID, to role: TrailRouteRole) throws {
        let ri = try routeIdx(id)
        if role == .group, !routes[ri].entries.isEmpty {
            throw TrailFileError("Nur eine Route ohne Abschnitte kann eine Gruppe sein.")
        }
        if role != .group, routes[ri].entries.isEmpty {
            throw TrailFileError("Eine Route ohne Abschnitte kann nur eine Gruppe sein.")
        }
        routes[ri].role = role
    }

    /// Makes a route part of another route (a section) or of a group, or of nothing.
    public mutating func setPartOf(_ id: TrailID, of parent: TrailID?) throws {
        let ri = try routeIdx(id)
        if let p = parent {
            var cur: TrailID? = p
            while let c = cur {
                if c == id { throw TrailFileError("Eine Route kann nicht Teil von sich selbst sein.") }
                guard let r = route(c) else { throw TrailFileError("Route nicht gefunden.") }
                cur = r.partOf
            }
        }
        routes[ri].partOf = parent
    }

    /// Creates an empty group that other routes can be part of.
    @discardableResult
    public mutating func addGroup(name: String) -> TrailID {
        let id = newID()
        routes.append(TrailRoute(id: id, name: name, entries: [], role: .group))
        return id
    }

    public mutating func deleteRoute(_ id: TrailID) throws {
        _ = try routeIdx(id)
        routes.removeAll { $0.id == id }
        for i in routes.indices {
            if routes[i].alternateOf == id { routes[i].alternateOf = nil }
            if routes[i].partOf == id { routes[i].partOf = nil }
        }
    }

    // MARK: Combining files

    /// Adds another network (for example a second GPX file with an alternate).
    /// Ids that collide get new ones; nodes at the same position are joined.
    public mutating func append(_ other: TrailNetwork) {
        var nodeMap: [TrailID: TrailID] = [:]
        var edgeMap: [TrailID: TrailID] = [:]
        var routeMap: [TrailID: TrailID] = [:]
        for n in other.nodes {
            if let existing = nodes.first(where: { $0.coord.sameHorizontal(n.coord) }) {
                nodeMap[n.id] = existing.id
            } else {
                let id = allIDs.contains(n.id) ? newID() : n.id
                nodeMap[n.id] = id
                nodes.append(TrailNode(id: id, coord: n.coord))
            }
        }
        for e in other.edges {
            var c = e
            c.id = allIDs.contains(e.id) ? newID() : e.id
            c.start = nodeMap[e.start] ?? e.start
            c.end = nodeMap[e.end] ?? e.end
            if let s = node(c.start) { c.points[0] = s.coord }
            if let t = node(c.end) { c.points[c.points.count - 1] = t.coord }
            edgeMap[e.id] = c.id
            edges.append(c)
        }
        for r in other.routes { routeMap[r.id] = allIDs.contains(r.id) ? newID() : r.id }
        for r in other.routes {
            var c = r
            c.id = routeMap[r.id]!
            c.entries = r.entries.map {
                RouteEntry(edge: edgeMap[$0.edge] ?? $0.edge, reversed: $0.reversed, gapBefore: $0.gapBefore)
            }
            c.alternateOf = r.alternateOf.flatMap { routeMap[$0] }
            c.partOf = r.partOf.flatMap { routeMap[$0] }
            routes.append(c)
        }
        for (k, v) in other.tags where tags[k] == nil { tags[k] = v }
    }

    // MARK: Statistics

    public func length(of edge: TrailEdge) -> Double { Geodesy.length(edge.points) }

    public func length(of route: TrailRoute) -> Double {
        route.entries.reduce(0) { $0 + (edge($1.edge).map { Geodesy.length($0.points) } ?? 0) }
    }

    public func ascentDescent(of route: TrailRoute) -> (up: Double, down: Double) {
        route.entries.reduce((0.0, 0.0)) { acc, entry in
            guard let e = edge(entry.edge) else { return acc }
            let r = Geodesy.ascentDescent(e.points)
            return entry.reversed ? (acc.0 + r.down, acc.1 + r.up) : (acc.0 + r.up, acc.1 + r.down)
        }
    }
}
