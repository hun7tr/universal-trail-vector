import Dispatch
import Foundation
import UniversalTrailVector

let usageText = """
tvr: Universal Trail Vector command-line tool

  tvr convert IN.gpx OUT.tvr [--precision 5] [--elevation-precision 0] [--simplify 1]
                             [--levels 10,40,160,640,2560] [--chunk 1024] [--generator TEXT]
  tvr info FILE.tvr
  tvr togpx FILE.tvr OUT.gpx [--level 0]
  tvr bench FILE.tvr [--gpx SOURCE.gpx] [--queries 1000]
  tvr synth IN.gpx OUT.tvr [--copies 87] [--gpx-out OUT.gpx]
"""

struct Arguments {
    var positional: [String] = []
    var options: [String: String] = [:]

    init(_ argv: ArraySlice<String>) {
        var it = argv.makeIterator()
        while let a = it.next() {
            if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if let eq = key.firstIndex(of: "=") {
                    options[String(key[..<eq])] = String(key[key.index(after: eq)...])
                } else {
                    options[key] = it.next() ?? ""
                }
            } else {
                positional.append(a)
            }
        }
    }

    func int(_ key: String, _ fallback: Int) -> Int { options[key].flatMap { Int($0) } ?? fallback }
    func double(_ key: String, _ fallback: Double) -> Double { options[key].flatMap { Double($0) } ?? fallback }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func milliseconds(_ body: () throws -> Void) rethrows -> Double {
    let t0 = DispatchTime.now().uptimeNanoseconds
    try body()
    return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
}

func f(_ v: Double, _ digits: Int = 2) -> String { String(format: "%.\(digits)f", v) }

func bytes(_ n: Int) -> String {
    n >= 1_000_000 ? "\(f(Double(n) / 1e6)) MB" : n >= 1000 ? "\(f(Double(n) / 1e3, 1)) KB" : "\(n) B"
}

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

// MARK: - Commands

func convert(_ args: Arguments) throws {
    guard args.positional.count == 2 else { fail(usageText) }
    let gpx = try GPXDocument(contentsOf: URL(fileURLWithPath: args.positional[0]))
    var o = GPXConversionOptions()
    o.coordinatePrecision = args.int("precision", 5)
    o.elevationPrecision = args.int("elevation-precision", 0)
    o.simplifyMeters = args.double("simplify", 1.0)
    o.write.simplifyMeters = o.simplifyMeters
    if let levels = args.options["levels"] {
        o.write.levelTolerances = levels.split(separator: ",").compactMap {
            Double($0.trimmingCharacters(in: .whitespaces))
        }
    }
    o.write.maxChunkVertices = args.int("chunk", 1024)
    if let g = args.options["generator"] { o.generator = g }
    let (net, warnings) = TrailNetwork.fromGPX(gpx, options: o)
    for w in warnings { print("warning: \(w)") }
    let data = try net.serialize(options: o.write)
    try data.write(to: URL(fileURLWithPath: args.positional[1]))
    print("wrote \(args.positional[1]): \(data.count) bytes")
}

func info(_ args: Arguments) throws {
    guard args.positional.count == 1 else { fail(usageText) }
    let file = try TVRFile(contentsOf: URL(fileURLWithPath: args.positional[0]))
    let v = try file.validate()
    let ele = file.hasElevation ? "\(f(pow(10, -Double(file.elevationPrecision)), file.elevationPrecision)) m" : "none"
    print("\(args.positional[0]): \(file.data.count) bytes, version \(file.versionMajor).\(file.versionMinor), "
        + "grid 1e-\(file.coordinatePrecision) deg, elevation \(ele): VALID")
    for t in file.tags(.file) { print("  tag \(t.key): \(t.value)") }
    print("sections:")
    for s in file.sections {
        print("  \(s.type)  \(String(repeating: " ", count: max(0, 9 - "\(s.length)".count)))\(s.length) bytes  "
            + "\(s.count) records\(s.critical ? "  critical" : "")")
    }
    print("network: \(file.nodes.count) nodes, \(file.edges.count) edges, \(file.routes.count) routes")
    for (ri, r) in file.routes.enumerated() {
        let alt = r.alternateOf.map { ", alternate of route \($0)" } ?? ""
        print("  route \(ri) \"\(file.string(r.name))\": \(r.entryCount) edges, \(f(Double(r.lengthMM) / 1e6)) km, "
            + "+\(r.ascentDM / 10) m / -\(r.descentDM / 10) m\(alt)")
    }
    print("levels:")
    for (li, l) in file.levels.enumerated() {
        let nv = v.vertices[li].reduce(0) { $0 + $1.count }
        let nb = l.chunkRange.reduce(0) { $0 + file.chunks[$1].geomLength }
        let vectors = max(1, nv - file.edges.count)
        print("  level \(li): tolerance \(f(Double(l.toleranceMM) / 1000, 0)) m, \(l.chunkCount) chunks, "
            + "\(nv) vertices, \(nb) payload bytes (\(f(Double(nb) / Double(vectors))) B/vector)")
    }
    for w in file.warnings { print("warning: \(w)") }
}

func togpx(_ args: Arguments) throws {
    guard args.positional.count == 2 else { fail(usageText) }
    let file = try TVRFile(contentsOf: URL(fileURLWithPath: args.positional[0]))
    try file.validate()
    try file.gpx(level: args.int("level", 0)).write(toFile: args.positional[1], atomically: true, encoding: .utf8)
    print("wrote \(args.positional[1])")
}

func bench(_ args: Arguments) throws {
    guard args.positional.count == 1 else { fail(usageText) }
    let url = URL(fileURLWithPath: args.positional[0])
    var file = try TVRFile(contentsOf: url)
    print("benchmark: \(args.positional[0]) (\(bytes(file.data.count)), \(file.edges.count) edges, "
        + "\(file.routes.count) routes)")

    let opens = 50
    let tOpen = try milliseconds { for _ in 0 ..< opens { file = try TVRFile(contentsOf: url) } } / Double(opens)
    let tOpenFast = try milliseconds {
        for _ in 0 ..< opens { file = try TVRFile(contentsOf: url, verifyChecksums: false) }
    } / Double(opens)
    print("  open file and read tables: \(f(tOpen, 3)) ms (\(f(tOpenFast, 3)) ms without CRC check)")

    var level0: [GridPoint] = []
    for (li, l) in file.levels.enumerated() {
        var count = 0
        let runs = 5
        var all: [GridPoint] = []
        let t = try milliseconds {
            for _ in 0 ..< runs {
                all.removeAll(keepingCapacity: true)
                for ei in file.edges.indices { all += try file.vertices(edge: ei, level: li) }
            }
        } / Double(runs)
        count = all.count
        if li == 0 { level0 = all }
        print("  decode level \(li) (\(f(Double(l.toleranceMM) / 1000, 0)) m): \(count) vertices in \(f(t, 3)) ms")
    }

    let queries = args.int("queries", 1000)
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
    print("  where am I on the trail: \(f(tQuery * 1000, 1)) µs per query (\(found)/\(queries) found)")

    if let gpxPath = args.options["gpx"] {
        let gpxURL = URL(fileURLWithPath: gpxPath)
        let size = try Data(contentsOf: gpxURL).count
        var points = 0
        let tGPX = try milliseconds {
            let doc = try GPXDocument(contentsOf: gpxURL)
            points = doc.lines.reduce(0) { $0 + $1.points.count }
        }
        print("  for comparison, parse GPX: \(bytes(size)), \(points) points in \(f(tGPX, 1)) ms")
    }
}

func synth(_ args: Arguments) throws {
    guard args.positional.count == 2 else { fail(usageText) }
    let gpx = try GPXDocument(contentsOf: URL(fileURLWithPath: args.positional[0]))
    var base: [TrailNetwork.Point] = []
    for p in gpx.lines.flatMap(\.points) {
        if let last = base.last, last.longitude == p.longitude, last.latitude == p.latitude { continue }
        base.append(p)
    }
    guard base.count >= 2 else { fail("not enough points") }
    let copies = args.int("copies", 87)
    let dLon = base[base.count - 1].longitude - base[0].longitude
    let dLat = base[base.count - 1].latitude - base[0].latitude
    let net = TrailNetwork(coordinatePrecision: 5, elevationPrecision: 0, hasElevation: true)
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
                            entries: (0 ..< copies).map { RouteEntry(edge: $0, reversed: false) })
    for (k, c) in stride(from: 4, to: copies, by: 10).enumerated() {
        net.addRoute(name: "Alternate around section \(c + 1)",
                     entries: [RouteEntry(edge: copies + k, reversed: false)], alternateOf: main)
    }
    net.setFileTag("name", "Synthetic long trail (\(copies) copies of \(gpx.name ?? "a track"))")
    if let a = gpx.attribution { net.setFileTag("attribution", a) }
    if let l = gpx.license { net.setFileTag("license", l) }
    net.setFileTag("generator", "tvr synth")
    var data = Data()
    let tWrite = try milliseconds { data = try net.serialize() }
    try data.write(to: URL(fileURLWithPath: args.positional[1]))
    let points = sections.reduce(0) { $0 + $1.count }
    print("wrote \(args.positional[1]): \(bytes(data.count)) from \(points) points "
        + "(build \(f(tBuild, 0)) ms, write \(f(tWrite, 0)) ms)")

    if let out = args.options["gpx-out"] {
        var lines = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
                     "<gpx version=\"1.1\" creator=\"tvr synth\" xmlns=\"http://www.topografix.com/GPX/1/1\">"]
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
        print("wrote \(out): \(bytes(text.utf8.count))")
    }
}

// MARK: - Main

let argv = CommandLine.arguments
guard argv.count >= 2 else { fail(usageText) }
let arguments = Arguments(argv.dropFirst(2))
do {
    switch argv[1] {
    case "convert": try convert(arguments)
    case "info": try info(arguments)
    case "togpx": try togpx(arguments)
    case "bench": try bench(arguments)
    case "synth": try synth(arguments)
    default: fail(usageText)
    }
} catch let error as TVRError {
    fail("INVALID: \(error)")
} catch {
    fail("error: \(error)")
}
