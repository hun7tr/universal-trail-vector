import Foundation
import UniversalTrailVector

/// `tvr bench` and `tvr synth`: measurements and synthetic test data.
enum Bench {
    static let help = """
    tvr bench FILE.tvr [--gpx SOURCE.gpx] [--queries 1000]

    Measures how fast a .tvr file opens, how fast each level of detail
    decodes and how long "where am I on the trail?" takes. With --gpx it also
    times parsing a GPX file for comparison.
    """

    static let synthHelp = """
    tvr synth IN.gpx OUT.tvr [--copies 87] [--gpx-out OUT.gpx]

    Builds a long synthetic test trail: the track of IN.gpx copied end to end,
    with an alternate around every tenth copy. 87 copies of the Teton test
    track give a main route of 4,619 km and 5,099 km of trail in all. Each
    copy moves further north-east, so too many copies run past the pole and
    are refused. --gpx-out also writes the main route (without the
    alternates) as GPX, for comparing sizes and reading times.
    """

    /// Small deterministic random generator for repeatable benchmarks.
    struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static func f(_ v: Double, _ digits: Int = 2) -> String { Text.fixed(v, digits) }

    static func xmlEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func bench(_ argv: [String], _ console: Console) throws -> Int32 {
        let args = try Arguments(argv, values: ["gpx", "queries"])
        guard args.positional.count == 1 else { throw UsageError("name one .tvr file") }
        let url = URL(fileURLWithPath: args.positional[0])
        var file = try TVRFile(contentsOf: url)
        console.print("benchmark: \(args.positional[0]) (\(Text.bytes(file.data.count)), \(file.edges.count) edges, "
            + "\(file.routes.count) routes)")

        let opens = 50
        let tOpen = try milliseconds { for _ in 0 ..< opens { file = try TVRFile(contentsOf: url) } } / Double(opens)
        let tOpenFast = try milliseconds {
            for _ in 0 ..< opens { file = try TVRFile(contentsOf: url, verifyChecksums: false) }
        } / Double(opens)
        console.print("  open file and read tables: \(f(tOpen, 3)) ms (\(f(tOpenFast, 3)) ms without CRC check)")

        var level0: [GridPoint] = []
        for (li, l) in file.levels.enumerated() {
            let runs = 5
            var all: [GridPoint] = []
            let t = try milliseconds {
                for _ in 0 ..< runs {
                    all.removeAll(keepingCapacity: true)
                    for ei in file.edges.indices { all += try file.vertices(edge: ei, level: li) }
                }
            } / Double(runs)
            if li == 0 { level0 = all }
            console.print("  decode level \(li) (\(f(Double(l.toleranceMM) / 1000, 0)) m): \(all.count) vertices in \(f(t, 3)) ms")
        }
        guard !level0.isEmpty else { return 0 }

        let queries = try args.int("queries", default: 1000, in: 1 ... 10_000_000)
        var rng = SplitMix64(state: 42)
        let targets: [(Double, Double)] = (0 ..< queries).map { _ in
            let v = level0[Int.random(in: 0 ..< level0.count, using: &rng)]
            let (lon, lat) = file.degrees(v)
            return (lon + 20.0 / (111_320 * cos(lat * .pi / 180)), lat) // about 20 m east
        }
        var found = 0
        let tQuery = try milliseconds {
            for (lon, lat) in targets {
                if try file.nearestPosition(longitude: lon, latitude: lat, radius: 200) != nil { found += 1 }
            }
        } / Double(queries)
        console.print("  where am I on the trail: \(f(tQuery * 1000, 1)) µs per query (\(found)/\(queries) found)")

        if let gpxPath = args.string("gpx") {
            let gpxURL = URL(fileURLWithPath: gpxPath)
            let size = try Data(contentsOf: gpxURL).count
            var points = 0
            let tGPX = try milliseconds {
                let doc = try GPXDocument(contentsOf: gpxURL)
                points = doc.lines.reduce(0) { $0 + $1.points.count }
            }
            console.print("  for comparison, parse GPX: \(Text.bytes(size)), \(points) points in \(f(tGPX, 1)) ms")
        }
        return 0
    }

    static func synth(_ argv: [String], _ console: Console) throws -> Int32 {
        let args = try Arguments(argv, values: ["copies", "gpx-out"])
        guard args.positional.count == 2 else { throw UsageError("name the GPX file to copy and the .tvr file to write") }
        let gpx = try GPXDocument(contentsOf: URL(fileURLWithPath: args.positional[0]))
        var base: [TrailNetwork.Point] = []
        for p in gpx.lines.flatMap(\.points) {
            if let last = base.last, last.longitude == p.longitude, last.latitude == p.latitude { continue }
            base.append(p)
        }
        guard base.count >= 2 else { throw TVRError("not enough points in \(args.positional[0])") }
        let copies = try args.int("copies", default: 87, in: 1 ... 10_000)
        let dLon = base[base.count - 1].longitude - base[0].longitude
        let dLat = base[base.count - 1].latitude - base[0].latitude
        let net = try TrailNetwork(coordinatePrecision: 5, elevationPrecision: 0, hasElevation: true)
        var sections: [[TrailNetwork.Point]] = []
        var previousLast: TrailNetwork.Point?
        let tBuild = milliseconds {
            for c in 0 ..< copies {
                var pts = base.map { p -> TrailNetwork.Point in
                    (longitude: p.longitude + Double(c) * dLon, latitude: p.latitude + Double(c) * dLat,
                     elevation: p.elevation)
                }
                if let p = previousLast { pts[0] = p }
                previousLast = pts[pts.count - 1]
                sections.append(pts)
                net.addLine(pts, name: "Section \(c + 1)", simplifyMeters: 1.0)
            }
            // An alternate around every tenth section, running parallel 250 m to the east.
            for c in stride(from: 4, to: copies, by: 10) {
                var pts = sections[c]
                for k in 1 ..< pts.count - 1 { pts[k].longitude += 0.003 }
                net.addLine(pts, name: "Alternate \(c + 1)", simplifyMeters: 1.0)
            }
        }
        let main = net.addRoute(name: "Synthetic long trail",
                                entries: (0 ..< copies).map { RouteEntry(edge: $0, reversed: false) }, role: .main)
        for (k, c) in stride(from: 4, to: copies, by: 10).enumerated() {
            net.addRoute(name: "Alternate around section \(c + 1)",
                         entries: [RouteEntry(edge: copies + k, reversed: false)], alternateOf: main, role: .detour)
        }
        net.setFileTag("name", "Synthetic long trail (\(copies) copies of \(gpx.name ?? "a track"))")
        if let a = gpx.attribution { net.setFileTag("attribution", a) }
        if let l = gpx.license { net.setFileTag("license", l) }
        net.setFileTag("generator", "tvr synth")
        var data = Data()
        let tWrite = try milliseconds { data = try net.serialize() }
        try TVRFile(data: data).validate()
        try data.write(to: URL(fileURLWithPath: args.positional[1]))
        let points = sections.reduce(0) { $0 + $1.count }
        console.print("wrote \(args.positional[1]): \(Text.bytes(data.count)) from \(Text.grouped(points)) points "
            + "(build \(f(tBuild, 0)) ms, write \(f(tWrite, 0)) ms)")

        if let out = args.string("gpx-out") {
            var lines = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
                         "<gpx version=\"1.1\" creator=\"tvr synth\" xmlns=\"http://www.topografix.com/GPX/1/1\">",
                         "  <metadata>",
                         "    <name>\(xmlEscaped(net.fileTags.first { $0.key == "name" }?.value ?? "Synthetic long trail"))</name>"]
            if let a = gpx.attribution {
                let license = gpx.license.map { "<license>\(xmlEscaped($0))</license>" } ?? ""
                lines.append("    <copyright author=\"\(xmlEscaped(a))\">\(license)</copyright>")
            }
            lines.append("  </metadata>")
            for (c, pts) in sections.enumerated() {
                lines.append("  <trk><name>Section \(c + 1)</name><trkseg>")
                for p in pts {
                    lines.append("    <trkpt lat=\"\(f(p.latitude, 6))\" lon=\"\(f(p.longitude, 6))\">"
                        + "<ele>\(f(p.elevation ?? 0, 1))</ele></trkpt>")
                }
                lines.append("  </trkseg></trk>")
            }
            lines.append("</gpx>")
            let text = lines.joined(separator: "\n") + "\n"
            try text.write(toFile: out, atomically: true, encoding: .utf8)
            console.print("wrote \(out): \(Text.bytes(text.utf8.count))")
        }
        return 0
    }
}
