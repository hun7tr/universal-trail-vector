import Foundation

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
        /// One track; a route with gaps gets one segment per piece.
        func track(_ name: String, _ pieces: [[Coordinate]]) {
            out.append("  <trk><name>\(xml(name))</name>")
            for pts in pieces {
                out.append("  <trkseg>")
                for p in pts {
                    var s = "    <trkpt lat=\"\(num(p.lat))\" lon=\"\(num(p.lon))\">"
                    if let e = p.ele { s += "<ele>\(num(e))</ele>" }
                    out.append(s + "</trkpt>")
                }
                out.append("  </trkseg>")
            }
            out.append("  </trk>")
        }
        for r in net.routes where r.role != .group {
            r.entries.forEach { used.insert($0.edge) }
            track(r.name, net.pieces(of: r))
        }
        for e in net.edges where !used.contains(e.id) { track(e.name, [e.points]) }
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
