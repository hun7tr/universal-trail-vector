import Foundation
import UniversalTrailVector

// Both modules define `TrailNetwork` and `RouteEntry`. Inside this module the
// unqualified names are the editor's own; the package's are qualified.
private typealias PackageNetwork = UniversalTrailVector.TrailNetwork
private typealias PackageRouteEntry = UniversalTrailVector.RouteEntry

/// `TrailCodec` backed by the reference implementation, the
/// UniversalTrailVector package at the repository root. All `.tvr` reading,
/// writing and GPX parsing goes through it, so the format has one
/// implementation; the editor only converts between the package's records
/// and its own editable model.
public struct PackageCodec: TrailCodec {
    public init() {}

    // MARK: Reading

    public func readTVR(_ data: Data) throws -> TVRReadResult {
        let file: TVRFile
        let checked: TVRFile.ValidationResult
        do {
            file = try TVRFile(data: data)
            checked = try file.validate()
        } catch {
            throw TrailFileError("Die .tvr-Datei ist ungültig: \(error)")
        }
        func coordinate(_ g: GridPoint) -> Coordinate {
            let (lon, lat) = file.degrees(g)
            return Coordinate(lon: lon, lat: lat, ele: file.elevation(g))
        }
        func dict(_ tags: [(key: String, value: String)]) -> [String: String] {
            var d: [String: String] = [:]
            for t in tags { d[t.key] = t.value }
            return d
        }

        let nodes = file.nodes.enumerated().map { i, n in
            TrailNode(id: n.id, coord: coordinate(n.point), tags: dict(file.tags(.node, index: i)))
        }
        let edges = file.edges.enumerated().map { i, e in
            TrailEdge(id: e.id, start: nodes[e.startNode].id, end: nodes[e.endNode].id, name: file.string(e.name),
                      points: checked.vertices[0][i].map(coordinate), tags: dict(file.tags(.edge, index: i)))
        }
        let routes = file.routes.enumerated().map { i, r in
            TrailRoute(id: r.id, name: file.string(r.name),
                       entries: file.entries(route: i).map {
                           RouteEntry(edge: edges[$0.edge].id, reversed: $0.reversed, gapBefore: $0.gapBefore)
                       },
                       alternateOf: r.alternateOf.map { file.routes[$0].id },
                       tags: dict(file.tags(.route, index: i)),
                       role: TrailRouteRole(rawValue: r.role.rawValue) ?? TrailRouteRole.none,
                       partOf: r.partOf.map { file.routes[$0].id })
        }
        let network = TrailNetwork(nodes: nodes, edges: edges, routes: routes, tags: dict(file.tags(.file)))

        let levels = file.levels.indices.map { li -> TVRFileInfo.Level in
            let s = file.summary(level: li)
            return TVRFileInfo.Level(toleranceMeters: s.tolerance, chunkCount: s.chunks, vertexCount: s.vertices,
                                     payloadBytes: s.payloadBytes)
        }
        var options = TVRWriteOptions()
        options.coordPrecision = file.coordinatePrecision
        options.elevationPrecision = file.elevationPrecision
        options.level0Tolerance = levels.first?.toleranceMeters ?? options.level0Tolerance
        options.levelTolerances = levels.dropFirst().map(\.toleranceMeters)
        let info = TVRFileInfo(byteCount: data.count, versionMajor: Int(file.versionMajor),
                               versionMinor: Int(file.versionMinor), coordPrecision: file.coordinatePrecision,
                               elevationPrecision: file.elevationPrecision, hasElevation: file.hasElevation,
                               levels: levels,
                               sections: file.sections.map { .init(type: $0.type, bytes: $0.length, records: $0.count) },
                               warnings: file.warnings)
        return TVRReadResult(network: network, info: info, options: options)
    }

    // MARK: Writing

    public func writeTVR(_ network: TrailNetwork, options: TVRWriteOptions) throws -> Data {
        guard !network.edges.isEmpty else { throw TrailFileError("Der Trail enthält keine Abschnitte.") }
        if let problem = network.problems().first { throw TrailFileError(problem) }
        do {
            return try build(network, options: options).net.serialize(options: packageOptions(options))
        } catch let error as TrailFileError {
            throw error
        } catch {
            throw TrailFileError("Die Datei kann so nicht geschrieben werden: \(error)")
        }
    }

    private func packageOptions(_ options: TVRWriteOptions) -> PackageNetwork.WriteOptions {
        var o = PackageNetwork.WriteOptions()
        o.levelTolerances = options.levelTolerances.filter { $0 > options.level0Tolerance }.sorted()
        o.maxChunkVertices = options.maxChunkVertices
        o.simplifyMeters = options.level0Tolerance
        return o
    }

    /// Rebuilds the network in the package's writer with the editor's ids.
    private func build(_ network: TrailNetwork, options: TVRWriteOptions) throws -> (net: PackageNetwork, edgeIndex: [TrailID: Int]) {
        let hasZ = network.hasElevation
        let net = try PackageNetwork(coordinatePrecision: options.coordPrecision,
                                     elevationPrecision: options.elevationPrecision, hasElevation: hasZ)
        func point(_ c: Coordinate) -> PackageNetwork.Point { (c.lon, c.lat, hasZ ? c.ele : nil) }

        // only nodes that edges use, in network order
        let used = Set(network.edges.flatMap { [$0.start, $0.end] })
        var nodeIndex: [TrailID: Int] = [:]
        for n in network.nodes where used.contains(n.id) {
            nodeIndex[n.id] = try net.addNode(point(n.coord), id: n.id, tags: Self.ordered(n.tags))
        }
        var edgeIndex: [TrailID: Int] = [:]
        for e in network.edges {
            guard let s = nodeIndex[e.start], let t = nodeIndex[e.end] else {
                throw TrailFileError("Abschnitt „\(e.name)“ verweist auf einen fehlenden Knoten.")
            }
            edgeIndex[e.id] = try net.addEdge(e.points.map(point), from: s, to: t, name: e.name, id: e.id,
                                              tags: Self.ordered(e.tags))
        }
        var routeIndex: [TrailID: Int] = [:]
        for (i, r) in network.routes.enumerated() { routeIndex[r.id] = i }
        for r in network.routes {
            let entries = try r.entries.map { entry -> PackageRouteEntry in
                guard let ei = edgeIndex[entry.edge] else {
                    throw TrailFileError("Route „\(r.name)“ verweist auf einen fehlenden Abschnitt.")
                }
                return PackageRouteEntry(edge: ei, reversed: entry.reversed, gapBefore: entry.gapBefore)
            }
            net.addRoute(name: r.name, entries: entries, alternateOf: r.alternateOf.flatMap { routeIndex[$0] },
                         tags: Self.ordered(r.tags), id: r.id,
                         role: UniversalTrailVector.RouteRole(flags: r.role.rawValue),
                         partOf: r.partOf.flatMap { routeIndex[$0] })
        }
        for (k, v) in Self.ordered(network.tags) { net.setFileTag(k, v) }
        return (net, edgeIndex)
    }

    /// Tags in a stable order: the recommended file tags (SPEC.md 4.2) first,
    /// then the rest by key. Keeps files written from the same network identical.
    static func ordered(_ tags: [String: String]) -> [(key: String, value: String)] {
        let known = ["name", "description", "attribution", "license", "source", "generator", "created"]
        let first = known.compactMap { k in tags[k].map { (key: k, value: $0) } }
        let rest = tags.filter { !known.contains($0.key) }.sorted { $0.key < $1.key }.map { (key: $0.key, value: $0.value) }
        return first + rest
    }

    // MARK: GPX

    public func importGPX(_ data: Data, options: GPXImportOptions) throws -> TrailNetwork {
        do {
            let doc = try GPXDocument(data: data)
            var o = GPXConversionOptions()
            o.coordinatePrecision = options.coordPrecision
            o.elevationPrecision = 2 // keep centimeters in the editor; the saved file rounds as set
            o.simplifyMeters = options.simplifyMeters
            o.generator = "Universal Trail Vector Trail Editor"
            o.write.simplifyMeters = options.simplifyMeters
            let net = try PackageNetwork.fromGPX(doc, options: o).network
            guard !net.edges.isEmpty else {
                throw TrailFileError("Die GPX-Datei enthält keine Linie mit mindestens zwei Punkten.")
            }
            return try readTVR(net.serialize(options: o.write)).network
        } catch let error as TrailFileError {
            throw error
        } catch {
            throw TrailFileError("Die GPX-Datei kann nicht gelesen werden: \(error)")
        }
    }

    public func exportGPX(_ network: TrailNetwork) throws -> Data { GPXExport.data(network) }
}
