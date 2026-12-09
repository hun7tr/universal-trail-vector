import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// The parts of a GPX file that the converter uses: metadata, tracks and routes.
public struct GPXDocument {
    public struct Line {
        public var name: String
        public var points: [TrailNetwork.Point]
    }

    public var name: String?
    public var description: String?
    public var attribution: String?
    public var license: String?
    public var creator: String?
    /// Track segments first (in document order), then routes, as in the prototype.
    public var lines: [Line]

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    public init(data: Data) throws {
        let delegate = GPXParserDelegate()
        // Feed the parser through a stream, which hands the XML over in small pieces.
        // XMLParser(data:) passes everything at once, and libxml2 (behind XMLParser on
        // Linux) rejects a single piece over 10 MB. A GPX file of a long trail is larger.
        let parser = XMLParser(stream: InputStream(data: data))
        parser.delegate = delegate
        let ok = parser.parse()
        if let error = delegate.error { throw error }
        guard ok else { throw TVRError("GPX is not valid XML: \(parser.parserError.map { "\($0)" } ?? "unknown error")") }
        name = delegate.meta["name"]
        description = delegate.meta["desc"]
        attribution = delegate.meta["attribution"]
        license = delegate.meta["license"]
        creator = delegate.creator
        lines = delegate.trackLines + delegate.routeLines
    }
}

final class GPXParserDelegate: NSObject, XMLParserDelegate {
    var stack: [String] = []
    var text = ""
    var creator: String?
    var meta: [String: String] = [:]
    var seenMeta = Set<String>()
    var trackLines: [GPXDocument.Line] = []
    var routeLines: [GPXDocument.Line] = []
    var error: TVRError?

    // Current objects
    var trackName: String?
    var trackSegments: [[TrailNetwork.Point]] = []
    var segment: [TrailNetwork.Point] = []
    var routeName: String?
    var routePoints: [TrailNetwork.Point] = []
    var point: (lon: Double, lat: Double)?
    var pointElevation: Double??
    var seenCopyright = false
    var inFirstCopyright = false
    var seenLicense = false

    static func local(_ name: String) -> String {
        if let i = name.lastIndex(of: ":") { return String(name[name.index(after: i)...]) }
        return name
    }

    var parent: String { stack.count >= 2 ? stack[stack.count - 2] : "" }

    func fail(_ parser: XMLParser, _ message: String) {
        if error == nil { error = TVRError(message) }
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:])
    {
        let name = Self.local(elementName)
        stack.append(name)
        text = ""
        let depth = stack.count
        switch (depth, name, parent) {
        case (1, "gpx", _):
            creator = attributeDict["creator"]
        case (2, "trk", "gpx"):
            trackName = nil
            trackSegments = []
        case (2, "rte", "gpx"):
            routeName = nil
            routePoints = []
        case (3, "copyright", "metadata"):
            inFirstCopyright = !seenCopyright
            if !seenCopyright, let author = attributeDict["author"], !author.isEmpty {
                meta["attribution"] = author
            }
            seenCopyright = true
        case (3, "trkseg", "trk"):
            segment = []
        case (4, "trkpt", "trkseg"), (3, "rtept", "rte"):
            guard let lonText = attributeDict["lon"], let latText = attributeDict["lat"],
                  let lon = Double(lonText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let lat = Double(latText.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return fail(parser, "GPX point without valid lat/lon") }
            guard lon.isFinite, lat.isFinite, (-180 ... 180).contains(lon), (-90 ... 90).contains(lat) else {
                return fail(parser, "GPX point with lat/lon out of range: \(latText), \(lonText)")
            }
            point = (lon, lat)
            pointElevation = nil
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?)
    {
        let name = Self.local(elementName)
        let depth = stack.count
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (depth, name, parent) {
        case (3, "name", "metadata"), (3, "desc", "metadata"):
            if !seenMeta.contains(name) {
                seenMeta.insert(name)
                if !text.isEmpty { meta[name] = trimmed }
            }
        case (4, "license", "copyright"):
            if inFirstCopyright, !seenLicense, stack.count >= 3, stack[stack.count - 3] == "metadata" {
                seenLicense = true
                if !text.isEmpty { meta["license"] = trimmed }
            }
        case (3, "name", "trk"):
            if trackName == nil { trackName = text.isEmpty ? "" : trimmed }
        case (3, "name", "rte"):
            if routeName == nil { routeName = text.isEmpty ? "" : trimmed }
        case (5, "ele", "trkpt"), (4, "ele", "rtept"):
            if pointElevation == nil {
                if text.isEmpty {
                    pointElevation = .some(nil)
                } else if let v = Double(trimmed), v.isFinite, abs(v) <= 100_000 {
                    pointElevation = .some(v)
                } else {
                    return fail(parser, "GPX elevation is not a usable number: \(trimmed)")
                }
            }
        case (4, "trkpt", "trkseg"):
            if let p = point { segment.append((p.lon, p.lat, pointElevation ?? nil)) }
            point = nil
        case (3, "rtept", "rte"):
            if let p = point { routePoints.append((p.lon, p.lat, pointElevation ?? nil)) }
            point = nil
        case (3, "trkseg", "trk"):
            trackSegments.append(segment)
        case (2, "trk", "gpx"):
            let base = trackName ?? ""
            for (i, seg) in trackSegments.enumerated() {
                trackLines.append(.init(name: trackSegments.count == 1 ? base : "\(base) (\(i + 1))", points: seg))
            }
        case (2, "rte", "gpx"):
            routeLines.append(.init(name: routeName ?? "", points: routePoints))
        default:
            break
        }
        stack.removeLast()
        text = ""
    }
}

// MARK: - Conversion

public struct GPXConversionOptions {
    public var coordinatePrecision = 5
    public var elevationPrecision = 0
    public var simplifyMeters = 1.0
    /// Joins tracks that touch, so that side trails and alternates get
    /// junctions: a line end that comes within this many meters of another
    /// line, or of a distant part of its own line, is moved onto it, and that
    /// line is split there. 0 joins only line ends that fall on the same grid
    /// position, as the prototype does. See also `findsSharedStretches` and
    /// `findsCrossings`.
    public var snapMeters = 0.0
    /// With `snapMeters` above 0: where a track runs along another track
    /// within that distance for 5 times that distance or 50 m, whichever is
    /// more, the stretch is stored once, and the junctions go where the
    /// tracks come together and part. The same holds along an earlier part of
    /// the track itself (10 times or 100 m): a track that comes back the way
    /// it went gets a spur.
    public var findsSharedStretches = true
    /// With `snapMeters` above 0: tracks that cross, or a track that crosses
    /// itself, get a junction there.
    public var findsCrossings = true
    public var write = TrailNetwork.WriteOptions()
    public var generator = "Universal Trail Vector (Swift)"
    public init() {}
}

extension TrailNetwork {
    /// Builds a network from GPX: each track segment or route becomes an edge,
    /// coinciding ends become shared nodes, and consecutive connecting lines
    /// are chained into routes. With `snapMeters` above 0, lines that touch,
    /// cross or run along each other are joined and split into several edges
    /// (see `LineJoiner`), and each line's route runs over the edges it uses.
    /// Warnings name lines that were skipped.
    public static func fromGPX(_ gpx: GPXDocument, options: GPXConversionOptions = .init()) throws
        -> (network: TrailNetwork, warnings: [String])
    {
        let allPoints = gpx.lines.flatMap(\.points)
        let hasZ = !allPoints.isEmpty && allPoints.allSatisfy { $0.elevation != nil }
        let net = try TrailNetwork(coordinatePrecision: options.coordinatePrecision,
                                   elevationPrecision: options.elevationPrecision, hasElevation: hasZ)
        var warnings: [String] = []
        // Each line's route entries, in order; a route of its own unless it connects to the line before.
        var chains: [(name: String, entries: [RouteEntry])] = []
        if options.snapMeters > 0 {
            guard options.snapMeters.isFinite, options.snapMeters <= 1000 else {
                throw TVRError("the snap distance must be 0 to 1000 meters, not \(options.snapMeters)")
            }
            // Lines with two distinct points or more take part in joining.
            var names: [String] = []
            var lines: [[Point]] = []
            for line in gpx.lines {
                var pts: [Point] = []
                pts.reserveCapacity(line.points.count)
                for p in line.points {
                    guard p.longitude.isFinite, p.latitude.isFinite, abs(p.longitude) <= 180, abs(p.latitude) <= 90 else {
                        throw TVRError("line \"\(line.name)\": position \(p.longitude), \(p.latitude) is not a valid longitude and latitude")
                    }
                    if let last = pts.last, last.longitude == p.longitude, last.latitude == p.latitude { continue }
                    pts.append(p)
                }
                if pts.count >= 2 {
                    names.append(line.name)
                    lines.append(pts)
                } else {
                    warnings.append("skipped line \"\(line.name)\" with fewer than 2 distinct points")
                }
            }
            var joiner = LineJoiner(lines: lines, tolerance: options.snapMeters, gridMeters: 111_319.49 / net.cs)
            joiner.findsSharedStretches = options.findsSharedStretches
            joiner.findsCrossings = options.findsCrossings
            joiner.run()

            // Own pieces become edges; a shared stretch uses the edges of the line it follows.
            var paths: [[LineJoiner.Step]] = []
            var lineEdges: [[(edge: Int?, start: Double, end: Double)]] = []
            for li in lines.indices {
                let pieces = joiner.pieces(of: li)
                let path = joiner.path(of: li, pieces: pieces)
                var own = Set<Int>()
                for step in path {
                    if case let .piece(k) = step { own.insert(k) }
                }
                var edges: [(edge: Int?, start: Double, end: Double)] = []
                for (k, piece) in pieces.enumerated() {
                    var edge: Int?
                    if own.contains(k) {
                        edge = net.addLine(piece.points, name: names[li], simplifyMeters: options.simplifyMeters)
                        if edge == nil, piece.end > piece.start {
                            warnings.append("skipped a piece of line \"\(names[li])\" shorter than the grid")
                        }
                    }
                    edges.append((edge, piece.start, piece.end))
                }
                paths.append(path)
                lineEdges.append(edges)
            }
            for li in lines.indices {
                var entries: [RouteEntry] = []
                for step in paths[li] {
                    switch step {
                    case let .piece(k):
                        if let e = lineEdges[li][k].edge { entries.append(RouteEntry(edge: e, reversed: false)) }
                    case let .shared(stretch):
                        let lo = min(stretch.from, stretch.to), hi = max(stretch.from, stretch.to)
                        let inside = lineEdges[stretch.target].compactMap { item -> Int? in
                            guard let e = item.edge, item.start >= lo - 1e-6, item.end <= hi + 1e-6,
                                  item.end > item.start || (item.start > lo && item.start < hi) else { return nil }
                            return e
                        }
                        if stretch.from <= stretch.to {
                            entries += inside.map { RouteEntry(edge: $0, reversed: false) }
                        } else {
                            entries += inside.reversed().map { RouteEntry(edge: $0, reversed: true) }
                        }
                    }
                }
                // Split a line's route where its edges do not connect, so that every route is valid.
                var current: [RouteEntry] = []
                var previousEnd: Int?
                for entry in entries {
                    let e = net.edges[entry.edge]
                    let (from, to) = entry.reversed ? (e.endNode, e.startNode) : (e.startNode, e.endNode)
                    if let p = previousEnd, p != from {
                        chains.append((names[li], current))
                        current = []
                    }
                    current.append(entry)
                    previousEnd = to
                }
                if !current.isEmpty { chains.append((names[li], current)) }
            }
        } else {
            for line in gpx.lines {
                if let ei = net.addLine(line.points, name: line.name, simplifyMeters: options.simplifyMeters) {
                    chains.append((line.name, [RouteEntry(edge: ei, reversed: false)]))
                } else {
                    warnings.append("skipped line \"\(line.name)\" with fewer than 2 distinct points")
                }
            }
        }
        func startNode(_ r: RouteEntry) -> Int { r.reversed ? net.edges[r.edge].endNode : net.edges[r.edge].startNode }
        func endNode(_ r: RouteEntry) -> Int { r.reversed ? net.edges[r.edge].startNode : net.edges[r.edge].endNode }
        var groups: [(name: String, entries: [RouteEntry])] = []
        for chain in chains {
            if let last = groups.last?.entries.last, endNode(last) == startNode(chain.entries[0]) {
                groups[groups.count - 1].entries += chain.entries
            } else {
                groups.append(chain)
            }
        }
        for g in groups {
            let name: String
            if groups.count == 1, let n = gpx.name, !n.isEmpty {
                name = n
            } else {
                name = g.name
            }
            net.addRoute(name: name, entries: g.entries)
        }
        for (key, value) in [("name", gpx.name), ("description", gpx.description),
                             ("attribution", gpx.attribution), ("license", gpx.license)]
        {
            if let value, !value.isEmpty { net.setFileTag(key, value) }
        }
        if let creator = gpx.creator, !creator.isEmpty {
            net.setFileTag("source", "GPX (creator: \(creator))")
        } else {
            net.setFileTag("source", "GPX")
        }
        net.setFileTag("generator", options.generator)
        return (net, warnings)
    }
}

// MARK: - Export

extension TVRFile {
    /// Exports a level as GPX: one track per route, then edges without a route.
    public func gpx(level: Int = 0) throws -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let p = coordinatePrecision, q = elevationPrecision
        func point(_ v: GridPoint) -> String {
            let (lon, lat) = degrees(v)
            var s = "    <trkpt lat=\"\(String(format: "%.\(p)f", lat))\" lon=\"\(String(format: "%.\(p)f", lon))\">"
            if let e = elevation(v) { s += "<ele>\(String(format: "%.\(q)f", e))</ele>" }
            return s + "</trkpt>"
        }
        let verts = (0 ..< edges.count).map { try? vertices(edge: $0, level: level) }
        var out = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<gpx version=\"1.1\" creator=\"Universal Trail Vector\" xmlns=\"http://www.topografix.com/GPX/1/1\">",
            "  <metadata>",
        ]
        if let n = fileTag("name") { out.append("    <name>\(esc(n))</name>") }
        if let d = fileTag("description") { out.append("    <desc>\(esc(d))</desc>") }
        if let a = fileTag("attribution") {
            let lic = fileTag("license").map { "<license>\(esc($0))</license>" } ?? ""
            out.append("    <copyright author=\"\(esc(a))\">\(lic)</copyright>")
        }
        out.append("  </metadata>")
        var used = Set<Int>()
        for (ri, r) in routes.enumerated() where r.role != .group {
            out.append("  <trk><name>\(esc(strings[r.name]))</name><trkseg>")
            var first = true
            for entry in entries(route: ri) {
                used.insert(entry.edge)
                if entry.gapBefore { // a gap starts a new track segment
                    out.append("  </trkseg><trkseg>")
                    first = true
                }
                guard let vs0 = verts[entry.edge] else { throw TVRError("cannot decode edge \(entry.edge)") }
                let vs = entry.reversed ? Array(vs0.reversed()) : vs0
                for v in (first ? vs[...] : vs.dropFirst()) { out.append(point(v)) }
                first = false
            }
            out.append("  </trkseg></trk>")
        }
        for ei in edges.indices where !used.contains(ei) {
            guard let vs = verts[ei] else { throw TVRError("cannot decode edge \(ei)") }
            out.append("  <trk><name>\(esc(strings[edges[ei].name]))</name><trkseg>")
            out += vs.map(point)
            out.append("  </trkseg></trk>")
        }
        out.append("</gpx>")
        return out.joined(separator: "\n") + "\n"
    }
}
