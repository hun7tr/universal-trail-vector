import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// The parts of a GPX file the editor uses.
public struct GPXDocument: Sendable {
    public struct Line: Sendable {
        public var name: String
        public var points: [Coordinate]
    }

    public var name = ""
    public var desc = ""
    public var attribution = ""
    public var license = ""
    public var creator = ""
    public var lines: [Line] = []
}

/// Reads tracks (`trk`/`trkseg`/`trkpt`) and routes (`rte`/`rtept`) from GPX 1.0 and 1.1.
public enum GPXParser {
    public static func parse(_ data: Data) throws -> GPXDocument {
        let delegate = Delegate()
        // Through a stream: XMLParser(data:) fails on Linux for files over 10 MB
        // (libxml2 limit), and long-distance trails as GPX are larger than that.
        let parser = XMLParser(stream: InputStream(data: data))
        parser.delegate = delegate
        guard parser.parse() else {
            let msg = parser.parserError.map { $0.localizedDescription } ?? "unbekannter Fehler"
            throw TrailFileError("GPX-Datei konnte nicht gelesen werden: \(msg)")
        }
        if let e = delegate.error { throw e }
        guard delegate.sawRoot else { throw TrailFileError("Keine GPX-Datei.") }
        return delegate.doc
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var doc = GPXDocument()
        var error: TrailFileError?
        var sawRoot = false
        var path: [String] = []
        var text = ""
        var trackName = ""
        var segments: [[Coordinate]] = []
        var points: [Coordinate] = []
        var point: Coordinate?

        func local(_ name: String) -> String {
            if let i = name.lastIndex(of: ":") { return String(name[name.index(after: i)...]) }
            return name
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes: [String: String] = [:]) {
            let name = local(elementName)
            path.append(name)
            text = ""
            switch name {
            case "gpx":
                sawRoot = true
                doc.creator = attributes["creator"] ?? ""
            case "trk":
                trackName = ""
                segments = []
            case "trkseg", "rte":
                points = []
                if name == "rte" { trackName = "" }
            case "trkpt", "rtept":
                guard let lat = attributes["lat"].flatMap(Double.init), let lon = attributes["lon"].flatMap(Double.init),
                      (-90...90).contains(lat), (-180...360).contains(lon) else {
                    error = TrailFileError("GPX-Punkt ohne gültige Koordinaten.")
                    parser.abortParsing()
                    return
                }
                point = Coordinate(lon: lon > 180 ? lon - 360 : lon, lat: lat)
            case "copyright":
                if path.dropLast().last == "metadata" { doc.attribution = attributes["author"] ?? "" }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            let name = local(elementName)
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let parent = path.count >= 2 ? path[path.count - 2] : ""
            switch name {
            case "ele" where parent == "trkpt" || parent == "rtept":
                point?.ele = Double(value)
            case "name":
                if parent == "trk" || parent == "rte" { trackName = value }
                else if parent == "metadata" || parent == "gpx" { doc.name = value }
            case "desc" where parent == "metadata" || parent == "gpx":
                doc.desc = value
            case "author" where parent == "metadata" && doc.attribution.isEmpty:
                break
            case "license" where parent == "copyright":
                doc.license = value
            case "trkpt", "rtept":
                if let p = point { points.append(p) }
                point = nil
            case "trkseg":
                segments.append(points)
            case "trk":
                for (i, seg) in segments.enumerated() {
                    doc.lines.append(.init(name: segments.count == 1 ? trackName : "\(trackName) (\(i + 1))", points: seg))
                }
            case "rte":
                doc.lines.append(.init(name: trackName, points: points))
            default:
                break
            }
            path.removeLast()
            text = ""
        }
    }
}

/// Builds a network from GPX lines, like `convert` in the prototype: each
/// line becomes an edge, coinciding line ends become shared nodes, and lines
/// that connect end to start are chained into routes.
public enum GPXImport {
    public static func network(from doc: GPXDocument, options: GPXImportOptions) throws -> TrailNetwork {
        let hasZ = doc.lines.contains { !$0.points.isEmpty } && doc.lines.allSatisfy { $0.points.allSatisfy { $0.ele != nil } }
        let grid = Grid(p: options.coordPrecision, q: 2, hasElevation: hasZ)
        var net = TrailNetwork()
        var taken = Set<TrailID>()
        var nodeAt: [GridPoint: TrailID] = [:]

        func nodeFor(_ c: Coordinate) -> TrailID {
            var key = grid.quantize(c)
            key.z = 0
            if let id = nodeAt[key] { return id }
            let id = TrailIDs.random(avoiding: taken)
            taken.insert(id)
            nodeAt[key] = id
            net.nodes.append(TrailNode(id: id, coord: c))
            return id
        }

        var edgeIDs: [TrailID] = []
        for line in doc.lines {
            var pts: [Coordinate] = []
            for p in line.points {
                var c = grid.snap(p)
                if !hasZ { c.ele = nil }
                if let last = pts.last, last.sameHorizontal(c) { continue }
                pts.append(c)
            }
            guard pts.count >= 2 else { continue }
            pts = Geodesy.densify(pts).map { grid.snap($0) }
            if options.simplifyMeters > 0 && pts.count > 2 {
                let imp = Geodesy.importance(pts, withElevation: hasZ, maxChord: 1000)
                pts = pts.indices.filter { imp[$0] > options.simplifyMeters }.map { pts[$0] }
            }
            let s = nodeFor(pts[0]), t = nodeFor(pts[pts.count - 1])
            pts[0] = net.node(s)!.coord
            pts[pts.count - 1] = net.node(t)!.coord
            let id = TrailIDs.random(avoiding: taken)
            taken.insert(id)
            net.edges.append(TrailEdge(id: id, start: s, end: t, name: line.name, points: pts))
            edgeIDs.append(id)
        }
        guard !net.edges.isEmpty else { throw TrailFileError("Die GPX-Datei enthält keine Linie mit mindestens zwei Punkten.") }

        var groups: [[TrailEdge]] = []
        for e in net.edges {
            if let last = groups.last?.last, last.end == e.start { groups[groups.count - 1].append(e) }
            else { groups.append([e]) }
        }
        for g in groups {
            let name = groups.count == 1 && !doc.name.isEmpty ? doc.name : g[0].name
            let id = TrailIDs.random(avoiding: taken)
            taken.insert(id)
            net.routes.append(TrailRoute(id: id, name: name, entries: g.map { RouteEntry(edge: $0.id) }))
        }

        if !doc.name.isEmpty { net.tags["name"] = doc.name }
        if !doc.desc.isEmpty { net.tags["description"] = doc.desc }
        if !doc.attribution.isEmpty { net.tags["attribution"] = doc.attribution }
        if !doc.license.isEmpty { net.tags["license"] = doc.license }
        net.tags["source"] = "GPX" + (doc.creator.isEmpty ? "" : " (creator: \(doc.creator))")
        net.tags["generator"] = "Universal Trail Vector Trail Editor"
        return net
    }
}

/// Writes the network as GPX 1.1: one track per route, plus one per edge that
/// no route uses.
public enum GPXExport {
    public static func data(_ net: TrailNetwork) -> Data {
        var out = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
                   "<gpx version=\"1.1\" creator=\"Universal Trail Vector Trail Editor\" xmlns=\"http://www.topografix.com/GPX/1/1\">",
                   "  <metadata>"]
        if let n = net.tags["name"], !n.isEmpty { out.append("    <name>\(xml(n))</name>") }
        if let d = net.tags["description"], !d.isEmpty { out.append("    <desc>\(xml(d))</desc>") }
        if let a = net.tags["attribution"], !a.isEmpty {
            let lic = net.tags["license"].map { "<license>\(xml($0))</license>" } ?? ""
            out.append("    <copyright author=\"\(xml(a))\">\(lic)</copyright>")
        }
        out.append("  </metadata>")
        var used = Set<TrailID>()
        func track(_ name: String, _ pts: [Coordinate]) {
            out.append("  <trk><name>\(xml(name))</name><trkseg>")
            for p in pts {
                var s = "    <trkpt lat=\"\(num(p.lat))\" lon=\"\(num(p.lon))\">"
                if let e = p.ele { s += "<ele>\(num(e))</ele>" }
                out.append(s + "</trkpt>")
            }
            out.append("  </trkseg></trk>")
        }
        for r in net.routes {
            r.entries.forEach { used.insert($0.edge) }
            track(r.name, net.points(of: r))
        }
        for e in net.edges where !used.contains(e.id) { track(e.name, e.points) }
        out.append("</gpx>")
        return Data((out.joined(separator: "\n") + "\n").utf8)
    }

    static func xml(_ s: String) -> String {
        var o = ""
        for ch in s {
            switch ch {
            case "&": o += "&amp;"
            case "<": o += "&lt;"
            case ">": o += "&gt;"
            case "\"": o += "&quot;"
            case "'": o += "&apos;"
            default: o.append(ch)
            }
        }
        return o
    }

    /// Shortest decimal that round-trips, without exponent notation.
    static func num(_ v: Double) -> String {
        let s = "\(v)"
        if !s.contains("e") { return s.hasSuffix(".0") ? String(s.dropLast(2)) : s }
        return String(format: "%.9f", v)
    }
}
