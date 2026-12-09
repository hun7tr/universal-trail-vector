import Foundation
import UniversalTrailVector

// The data that `tvr inspect` shows. The same structs are written by `--json`,
// so their property names are the JSON keys.

/// One inspected file.
struct FileReport: Codable {
    var file: String
    /// "tvr" or "gpx".
    var type: String
    var bytes: Int
    /// The file follows the specification (.tvr) or could be read (GPX).
    var valid: Bool
    var error: String?
    var warnings: [String] = []
    var tvr: TVRReport?
    var gpx: GPXReport?
}

struct Position: Codable, Equatable {
    var latitude: Double
    var longitude: Double

    init(longitude: Double, latitude: Double) {
        self.latitude = (latitude * 1e7).rounded() / 1e7
        self.longitude = (longitude * 1e7).rounded() / 1e7
    }
}

struct Extent: Codable {
    var south: Double
    var west: Double
    var north: Double
    var east: Double
    var widthKm: Double
    var heightKm: Double

    init(west: Double, south: Double, east: Double, north: Double) {
        self.south = south
        self.west = west
        self.north = north
        self.east = east
        // About: east-west along the middle latitude, north-south along a meridian.
        let midLat = (south + north) / 2
        var span = east - west
        if span < 0 { span += 360 }
        let rad = Double.pi / 180
        widthKm = round3(6371.0088 * span * rad * cos(midLat * rad))
        heightKm = round3(6371.0088 * (north - south) * rad)
    }
}

struct Spacing: Codable {
    /// Median distance between neighbouring points, meters.
    var medianM: Double
    var maxM: Double

    init?(_ segments: [Double]) {
        guard !segments.isEmpty else { return nil }
        let sorted = segments.sorted()
        medianM = round2(sorted[sorted.count / 2])
        maxM = round2(sorted[sorted.count - 1])
    }
}

struct Tag: Codable {
    var key: String
    var value: String
}

struct TVRReport: Codable {
    struct Grid: Codable {
        /// Coordinates in units of 10^-precision degrees.
        var precision: Int
        /// Size of one grid step in meters at the equator, about.
        var stepM: Double
    }

    struct Elevation: Codable {
        /// Elevations in units of 10^-precision meters.
        var precision: Int
        var minM: Double?
        var maxM: Double?
    }

    struct Network: Codable {
        /// Nodes tagged junction=yes: where paths of the map meet the trail.
        var sidePathJunctions: Int = 0
        var nodes: Int
        var edges: Int
        var routes: Int
        /// Sum of all edges: every piece of trail counted once.
        var lengthKm: Double
        /// Nodes where three or more edges meet.
        var junctions: Int
        /// Nodes where exactly one edge ends: trail ends and dead ends.
        var openEnds: Int
        /// Groups of edges that touch each other. 1 means everything is connected.
        var pieces: Int
        var edgesWithoutRoute: Int
    }

    struct Route: Codable {
        var index: Int
        var id: String
        var name: String
        var edges: Int
        var lengthKm: Double
        var ascentM: Double
        var descentM: Double
        /// What the route is, as the file states it: main, detour, terminus,
        /// access, section or group. Nil when not stated.
        var role: String?
        /// Index of the parent route, for an alternate.
        var alternateOf: Int?
        /// Indices of routes that are alternates of this one.
        var alternates: [Int]
        /// Index of the route or group this route is part of.
        var partOf: Int?
        /// Indices of routes that are part of this one (sections, or the members of a group).
        var parts: [Int]
        /// Places where the route has no geometry and continues elsewhere.
        var gaps: Int
        var start: Position?
        var end: Position?
        var loop: Bool
        /// Junctions the route passes, its ends included.
        var junctions: Int
        /// For an alternate: whether it starts and ends on its parent route.
        var joinsParent: Bool?
    }

    struct Junction: Codable {
        var node: Int
        var id: String
        var position: Position
        /// Number of edge ends at this node.
        var edges: Int
        /// Routes that pass or end here.
        var routes: [Int]
    }

    struct Edge: Codable {
        var index: Int
        var id: String
        var name: String
        var startNode: Int
        var endNode: Int
        var lengthKm: Double
        var vertices: Int
        var routes: [Int]
    }

    struct Level: Codable {
        var level: Int
        /// Largest allowed deviation from full detail, meters (level 0: from the source).
        var toleranceM: Double
        var chunks: Int
        var vertices: Int
        var bytes: Int
        var bytesPerVertex: Double
        /// Vertices relative to level 0.
        var share: Double
    }

    struct Section: Codable {
        var type: String
        var bytes: Int
        var records: Int
        var critical: Bool
    }

    var version: String
    var grid: Grid
    var elevation: Elevation?
    var tags: [Tag]
    var extent: Extent?
    /// Distances between neighbouring level-0 vertices.
    var spacing: Spacing?
    var network: Network
    var routes: [Route]
    var junctions: [Junction]
    var edges: [Edge]
    var levels: [Level]
    var sections: [Section]
    /// Map layers (SPEC.md 1.7), if the file has any.
    var map: MapReport? = nil
}

struct GPXReport: Codable {
    struct Line: Codable {
        var name: String
        var points: Int
        var lengthKm: Double
    }

    /// What `tvr convert` with default settings makes of the file.
    struct Conversion: Codable {
        /// Track ends this close to another track were joined to it.
        var snapMeters: Double
        var bytes: Int
        var shareOfGPX: Double
        var nodes: Int
        var edges: Int
        var routes: Int
        var junctions: Int
        var pieces: Int
        var warnings: [String]
    }

    var name: String?
    var creator: String?
    var attribution: String?
    var license: String?
    /// Track segments first, then routes, as the converter reads them.
    var lines: [Line]
    var points: Int
    var lengthKm: Double
    var hasElevation: Bool
    var extent: Extent?
    var spacing: Spacing?
    var conversion: Conversion?
    var conversionError: String?
}

func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
func hexID(_ id: UInt64) -> String {
    let s = String(id, radix: 16)
    return String(repeating: "0", count: max(0, 16 - s.count)) + s
}

// MARK: - Network analysis

/// How the edges of a file connect: degrees, junctions, connected pieces and
/// which routes use which edge.
struct NetworkAnalysis {
    let degree: [Int]
    let nodeEdges: [[Int]]
    let edgeRoutes: [[Int]]
    let junctions: [Int]
    let openEnds: Int
    let pieces: Int

    init(_ file: TVRFile) {
        var degree = [Int](repeating: 0, count: file.nodes.count)
        var nodeEdges = [[Int]](repeating: [], count: file.nodes.count)
        for (ei, e) in file.edges.enumerated() {
            degree[e.startNode] += 1
            degree[e.endNode] += 1
            nodeEdges[e.startNode].append(ei)
            if e.endNode != e.startNode { nodeEdges[e.endNode].append(ei) }
        }
        var edgeRoutes = [[Int]](repeating: [], count: file.edges.count)
        for (ri, r) in file.routes.enumerated() {
            for entry in file.entries(route: ri) where !edgeRoutes[entry.edge].contains(ri)
            {
                edgeRoutes[entry.edge].append(ri)
            }
        }
        // Union-find over nodes joined by edges.
        var parent = Array(file.nodes.indices)
        func root(_ n: Int) -> Int {
            var x = n
            while parent[x] != x {
                parent[x] = parent[parent[x]]
                x = parent[x]
            }
            return x
        }
        for e in file.edges {
            let a = root(e.startNode), b = root(e.endNode)
            if a != b { parent[a] = b }
        }
        var roots = Set<Int>()
        for n in file.nodes.indices where degree[n] > 0 { roots.insert(root(n)) }

        self.degree = degree
        self.nodeEdges = nodeEdges
        self.edgeRoutes = edgeRoutes
        junctions = file.nodes.indices.filter { degree[$0] >= 3 }
        openEnds = degree.filter { $0 == 1 }.count
        pieces = roots.count
    }

    func routes(atNode node: Int) -> [Int] {
        Array(Set(nodeEdges[node].flatMap { edgeRoutes[$0] })).sorted()
    }
}

extension TVRFile {
    /// Start and end node of a route, following the direction of its entries.
    func routeEnds(_ route: Int) -> (start: Int, end: Int)? {
        let list = entries(route: route)
        guard let first = list.first, let last = list.last else { return nil }
        let fe = edges[first.edge], le = edges[last.edge]
        return (first.reversed ? fe.endNode : fe.startNode, last.reversed ? le.startNode : le.endNode)
    }

    func routeNodes(_ route: Int) -> [Int] {
        var out: [Int] = []
        for entry in entries(route: route) {
            let e = edges[entry.edge]
            out += [e.startNode, e.endNode]
        }
        return out
    }

    func position(ofNode n: Int) -> Position {
        let (lon, lat) = degrees(nodes[n].point)
        return Position(longitude: lon, latitude: lat)
    }
}

// MARK: - Building reports

enum Reports {
    /// Describes an opened `.tvr` file. `geometry` is the result of
    /// `validate()`; without it (invalid file) figures that need the decoded
    /// geometry are left out.
    static func tvr(_ file: TVRFile, geometry: TVRFile.ValidationResult?) -> TVRReport {
        let net = NetworkAnalysis(file)
        let lengthMM = file.edges.reduce(UInt64(0)) { $0 &+ $1.lengthMM }

        var elevation: TVRReport.Elevation?
        if file.hasElevation {
            var e = TVRReport.Elevation(precision: file.elevationPrecision)
            if let level0 = geometry?.vertices.first {
                var lo = Int32.max, hi = Int32.min
                for edge in level0 {
                    for v in edge {
                        lo = min(lo, v.z)
                        hi = max(hi, v.z)
                    }
                }
                if lo <= hi {
                    e.minM = round2(Double(lo) / file.elevationUnitsPerMeter)
                    e.maxM = round2(Double(hi) / file.elevationUnitsPerMeter)
                }
            }
            elevation = e
        }

        var extent: Extent?
        if !file.edges.isEmpty {
            let (west, south) = file.degrees(GridPoint(x: file.bbox.minX, y: file.bbox.minY, z: 0))
            let (east, north) = file.degrees(GridPoint(x: file.bbox.maxX, y: file.bbox.maxY, z: 0))
            extent = Extent(west: west, south: south, east: east, north: north)
        }

        var spacing: Spacing?
        if let cumulative = geometry?.cumulativeMeters {
            var segments: [Double] = []
            segments.reserveCapacity(cumulative.reduce(0) { $0 + $1.count })
            for c in cumulative where c.count > 1 {
                for k in 1 ..< c.count { segments.append(c[k] - c[k - 1]) }
            }
            spacing = Spacing(segments)
        }

        var routes: [TVRReport.Route] = []
        for (ri, r) in file.routes.enumerated() {
            let ends = file.routeEnds(ri)
            let passed = Set(file.routeNodes(ri)).filter { net.degree[$0] >= 3 }
            var joinsParent: Bool?
            if let parent = r.alternateOf, let ends {
                let parentNodes = Set(file.routeNodes(parent))
                joinsParent = parentNodes.contains(ends.start) && parentNodes.contains(ends.end)
            }
            routes.append(TVRReport.Route(
                index: ri, id: hexID(r.id), name: file.string(r.name), edges: r.entryCount,
                lengthKm: round3(Double(r.lengthMM) / 1e6),
                ascentM: Double(r.ascentDM) / 10, descentM: Double(r.descentDM) / 10,
                role: r.role == .none ? nil : r.role.name,
                alternateOf: r.alternateOf,
                alternates: file.routes.indices.filter { file.routes[$0].alternateOf == ri },
                partOf: r.partOf, parts: file.parts(of: ri),
                gaps: file.entries(route: ri).filter(\.gapBefore).count,
                start: ends.map { file.position(ofNode: $0.start) }, end: ends.map { file.position(ofNode: $0.end) },
                loop: ends.map { $0.start == $0.end } ?? false,
                junctions: passed.count, joinsParent: joinsParent
            ))
        }

        let junctions = net.junctions.map { n in
            TVRReport.Junction(node: n, id: hexID(file.nodes[n].id), position: file.position(ofNode: n),
                               edges: net.degree[n], routes: net.routes(atNode: n))
        }

        let edges = file.edges.enumerated().map { ei, e in
            TVRReport.Edge(index: ei, id: hexID(e.id), name: file.string(e.name), startNode: e.startNode,
                           endNode: e.endNode, lengthKm: round3(Double(e.lengthMM) / 1e6),
                           vertices: e.vertexCount, routes: net.edgeRoutes[ei])
        }

        var levels: [TVRReport.Level] = []
        let fullVertices = file.levels.isEmpty ? 0 : file.summary(level: 0).vertices
        for li in file.levels.indices {
            let s = file.summary(level: li)
            levels.append(TVRReport.Level(
                level: li, toleranceM: s.tolerance, chunks: s.chunks, vertices: s.vertices, bytes: s.payloadBytes,
                bytesPerVertex: round2(Double(s.payloadBytes) / Double(max(1, s.vertices))),
                share: fullVertices > 0 ? round3(Double(s.vertices) / Double(fullVertices)) : 0
            ))
        }

        return TVRReport(
            version: "\(file.versionMajor).\(file.versionMinor)",
            grid: .init(precision: file.coordinatePrecision,
                        stepM: round3(111_319.49 / file.gridUnitsPerDegree)),
            elevation: elevation,
            tags: file.tags(.file).map { Tag(key: $0.key, value: $0.value) },
            extent: extent,
            spacing: spacing,
            network: .init(nodes: file.nodes.count, edges: file.edges.count, routes: file.routes.count,
                           lengthKm: round3(Double(lengthMM) / 1e6), junctions: net.junctions.count,
                           openEnds: net.openEnds, pieces: net.pieces,
                           edgesWithoutRoute: net.edgeRoutes.filter(\.isEmpty).count),
            routes: routes, junctions: junctions, edges: edges, levels: levels,
            sections: file.sections.map { .init(type: $0.type, bytes: $0.length, records: $0.count, critical: $0.critical) }
        )
    }

    static func gpx(_ doc: GPXDocument, bytes: Int, path: String, snapMeters: Double) -> GPXReport {
        var lines: [GPXReport.Line] = []
        var segments: [Double] = []
        var west = Double.infinity, south = Double.infinity, east = -Double.infinity, north = -Double.infinity
        var total = 0.0
        for line in doc.lines {
            var length = 0.0
            for (k, p) in line.points.enumerated() {
                west = min(west, p.longitude)
                east = max(east, p.longitude)
                south = min(south, p.latitude)
                north = max(north, p.latitude)
                guard k > 0 else { continue }
                let q = line.points[k - 1]
                let d = Geodesy.segmentDistance(lon1: q.longitude, lat1: q.latitude, lon2: p.longitude, lat2: p.latitude)
                if d > 0 { segments.append(d) }
                length += d
            }
            total += length
            lines.append(.init(name: line.name, points: line.points.count, lengthKm: round3(length / 1000)))
        }
        let all = doc.lines.flatMap(\.points)
        var report = GPXReport(
            name: doc.name, creator: doc.creator, attribution: doc.attribution, license: doc.license,
            lines: lines, points: all.count, lengthKm: round3(total / 1000),
            hasElevation: !all.isEmpty && all.allSatisfy { $0.elevation != nil },
            extent: all.isEmpty ? nil : Extent(west: west, south: south, east: east, north: north),
            spacing: Spacing(segments)
        )
        do {
            var options = GPXConversionOptions()
            options.snapMeters = snapMeters
            let (net, warnings) = try TrailNetwork.fromGPX(doc.namedAfterFile(path), options: options)
            let data = try net.serialize()
            let file = try TVRFile(data: data)
            let a = NetworkAnalysis(file)
            report.conversion = .init(snapMeters: snapMeters, bytes: data.count, shareOfGPX: round3(Double(data.count) / Double(max(1, bytes))),
                                      nodes: file.nodes.count, edges: file.edges.count, routes: file.routes.count,
                                      junctions: a.junctions.count, pieces: a.pieces, warnings: warnings)
        } catch {
            report.conversionError = "\(error)"
        }
        return report
    }
}
