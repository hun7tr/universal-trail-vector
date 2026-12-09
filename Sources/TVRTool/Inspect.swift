import Foundation
import UniversalTrailVector

/// `tvr inspect`: checks files and describes them.
enum Inspect {
    static let help = """
    tvr inspect FILE... [options]

    Checks .tvr files against the specification and describes them: size,
    grid, network (nodes, edges, routes, junctions), levels of detail, map
    layers and their sources, and sections. For a GPX file it lists the tracks and shows what a conversion
    with default settings would give. A folder inspects every .tvr and GPX
    file in it and its sub-folders.

      --json      machine-readable output: one object per file, an array when
                  there are several files (keys sorted, lengths in km,
                  heights and distances in m)
      --all       list every route and junction (default: the first 20)
      --edges     also list the edges
      --snap 10   for GPX files: how close (meters) tracks must come to be
                  joined, as in "tvr convert"

    Exit status: 0 when every file is valid, 1 otherwise.
    ("tvr info" is the same command.)
    """

    static let listLimit = 20

    static func run(_ argv: [String], _ console: Console) throws -> Int32 {
        let args = try Arguments(argv, values: ["snap"], flags: ["json", "all", "edges"])
        let snap = try args.double("snap", default: Convert.defaultSnapMeters)
        guard snap <= 1000 else { throw UsageError("--snap must be at most 1000 meters") }
        guard !args.positional.isEmpty else { throw UsageError("name at least one .tvr or GPX file or folder") }

        var paths: [String] = []
        for p in args.positional {
            if Path.isDirectory(p) {
                let found = Path.files(in: p, extensions: ["tvr", "gpx"])
                if found.isEmpty { console.error("\(p): no .tvr or GPX files in this folder") }
                paths += found.map { Path.join(p, $0) }
            } else {
                paths.append(p)
            }
        }
        guard !paths.isEmpty else { return 1 }

        let json = args.flag("json")
        var reports: [FileReport] = []
        var allValid = true
        for (i, path) in paths.enumerated() {
            let report = inspect(path, snapMeters: snap)
            allValid = allValid && report.valid
            if json {
                reports.append(report)
            } else {
                if i > 0 { console.print() }
                for line in render(report, all: args.flag("all"), edges: args.flag("edges")) { console.print(line) }
            }
        }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let single = args.positional.count == 1 && !Path.isDirectory(args.positional[0])
            let data = single ? try encoder.encode(reports[0]) : try encoder.encode(reports)
            console.print(String(decoding: data, as: UTF8.self))
        }
        return allValid ? 0 : 1
    }

    static func inspect(_ path: String, snapMeters: Double = Convert.defaultSnapMeters) -> FileReport {
        let url = URL(fileURLWithPath: path)
        let type = Path.fileExtension(path) == "gpx" ? "gpx" : "tvr"
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            return FileReport(file: path, type: type, bytes: 0, valid: false,
                              error: Path.exists(path) ? "cannot read the file" : "no such file")
        }
        if type == "gpx" {
            do {
                let doc = try GPXDocument(data: data)
                let gpx = Reports.gpx(doc, bytes: data.count, path: path, snapMeters: snapMeters)
                return FileReport(file: path, type: type, bytes: data.count, valid: true,
                                  warnings: gpx.conversion?.warnings ?? [], gpx: gpx)
            } catch {
                return FileReport(file: path, type: type, bytes: data.count, valid: false, error: "\(error)")
            }
        }
        let file: TVRFile
        do {
            file = try TVRFile(data: data)
        } catch {
            return FileReport(file: path, type: type, bytes: data.count, valid: false, error: "\(error)")
        }
        var report = FileReport(file: path, type: type, bytes: data.count, valid: true)
        var geometry: TVRFile.ValidationResult?
        do {
            geometry = try file.validate()
        } catch {
            report.valid = false
            report.error = "\(error)"
        }
        report.tvr = Reports.tvr(file, geometry: geometry)
        report.tvr?.network.sidePathJunctions = file.nodes.indices.filter { n in
            file.tags(.node, index: n).contains { $0.key == "junction" && $0.value == "yes" }
        }.count
        if file.map != nil {
            var layers: [TVRFile.MapLayerSummary]?
            do {
                layers = try file.validateMap()
            } catch {
                if report.valid {
                    report.valid = false
                    report.error = "map: \(error)"
                }
            }
            report.tvr?.map = MapReports.report(file, layers)
        }
        if report.valid, let w = file.warnings.first(where: { $0.hasPrefix("map ignored") }) {
            report.valid = false // a writer must not write a broken map (SPEC.md 7, rule 9)
            report.error = w
        }
        report.warnings = file.warnings
        return report
    }

    // MARK: Text output

    static func render(_ r: FileReport, all: Bool, edges: Bool) -> [String] {
        var out = [r.file]
        if let tvr = r.tvr {
            out += renderTVR(r, tvr, all: all, edges: edges)
        } else if let gpx = r.gpx {
            out += renderGPX(r, gpx, all: all)
        } else {
            out.append("  INVALID: \(r.error ?? "unknown error")")
        }
        for w in r.warnings { out.append("  warning: \(w)") }
        return out
    }

    /// "+2,245 m" or "-2,865 m", but "0 m" for no climb.
    private static func signed(_ meters: Double, _ sign: String) -> String {
        let m = Int(meters.rounded())
        return m == 0 ? "0 m" : "\(sign)\(Text.grouped(m)) m"
    }

    private static func more(_ shown: Int, of total: Int, _ what: String) -> [String] {
        total > shown ? ["  ... \(total - shown) more \(what) (show all with --all)"] : []
    }

    static func renderTVR(_ r: FileReport, _ t: TVRReport, all: Bool, edges showEdges: Bool) -> [String] {
        var out: [String] = []
        out.append("  \(Text.bytes(r.bytes)), format \(t.version), "
            + (r.valid ? "VALID" : "INVALID: \(r.error ?? "unknown error")"))
        let tagRows = t.tags.map { ["\($0.key)", $0.value] }
        out += Text.table(tagRows, [.left, .left], indent: "  ")

        var grid = "grid 10^-\(t.grid.precision)° (about \(Text.meters(t.grid.stepM)))"
        if let e = t.elevation {
            grid += ", elevation in \(Text.meters(pow(10, -Double(e.precision)))) steps"
            if let lo = e.minM, let hi = e.maxM {
                grid += ", \(Text.grouped(Int(lo.rounded()))) to \(Text.grouped(Int(hi.rounded()))) m"
            }
        } else {
            grid += ", no elevation"
        }
        out.append("  " + grid)
        if let x = t.extent {
            out.append("  extent \(Text.fixed(x.south, 4)) to \(Text.fixed(x.north, 4)) latitude, "
                + "\(Text.fixed(x.west, 4)) to \(Text.fixed(x.east, 4)) longitude "
                + "(about \(Text.distance(x.widthKm * 1000)) × \(Text.distance(x.heightKm * 1000)))")
        }
        if let s = t.spacing, let l0 = t.levels.first {
            out.append("  full detail: \(Text.plural(l0.vertices, "vertex", "vertices")), "
                + "\(Text.meters(s.medianM)) apart (median), longest segment \(Text.meters(s.maxM))")
        }

        let n = t.network
        out.append("")
        out.append("Network: \(Text.plural(n.nodes, "node")), \(Text.plural(n.edges, "edge")), "
            + "\(Text.plural(n.routes, "route")), \(Text.distance(n.lengthKm * 1000)) of trail")
        out.append("  \(Text.plural(n.junctions, "junction")) (3 or more edges meet), "
            + "\(Text.plural(n.openEnds, "open end")), "
            + (n.pieces == 1 ? "all connected" : "\(n.pieces) separate pieces"))
        if n.sidePathJunctions > 0 {
            out.append("  \(Text.plural(n.sidePathJunctions, "junction")) with side paths (nodes tagged junction=yes)")
        }

        if !t.routes.isEmpty {
            out.append("")
            out.append("Routes")
            let shown = all ? t.routes : Array(t.routes.prefix(listLimit))
            var rows = [["#", "name", "edges", "length", "ascent", "descent", "junctions", ""]]
            for route in shown {
                var notes: [String] = []
                if let role = route.role { notes.append(role) }
                if let p = route.alternateOf {
                    notes.append("alternate of \(p)")
                    // A terminus or access route is not meant to rejoin its parent.
                    if route.joinsParent == false, route.role != "terminus", route.role != "access" {
                        notes.append("NOT joined to it at both ends")
                    }
                }
                if !route.alternates.isEmpty {
                    notes.append("alternates: " + route.alternates.map(String.init).joined(separator: ", "))
                }
                if let p = route.partOf { notes.append("part of \(p)") }
                if !route.parts.isEmpty {
                    notes.append((route.role == "group" ? "routes: " : "sections: ")
                        + route.parts.map(String.init).joined(separator: ", "))
                }
                if route.gaps > 0 { notes.append(Text.plural(route.gaps, "gap")) }
                if route.loop { notes.append("loop") }
                rows.append(["\(route.index)", route.name.isEmpty ? "(no name)" : route.name, Text.grouped(route.edges),
                             Text.distance(route.lengthKm * 1000), signed(route.ascentM, "+"), signed(route.descentM, "-"),
                             Text.grouped(route.junctions),
                             notes.joined(separator: "; ")])
            }
            out += Text.table(rows, [.right, .left, .right, .right, .right, .right, .right, .left])
            out += more(shown.count, of: t.routes.count, "routes")
        }

        if !t.junctions.isEmpty {
            out.append("")
            out.append("Junctions")
            let shown = all ? t.junctions : Array(t.junctions.prefix(listLimit))
            var rows = [["node", "latitude, longitude", "edges", "routes"]]
            for j in shown {
                rows.append(["\(j.node)", Text.position(longitude: j.position.longitude, latitude: j.position.latitude),
                             "\(j.edges)", j.routes.isEmpty ? "-" : j.routes.map(String.init).joined(separator: ", ")])
            }
            out += Text.table(rows, [.right, .left, .right, .left])
            out += more(shown.count, of: t.junctions.count, "junctions")
        }

        if showEdges, !t.edges.isEmpty {
            out.append("")
            out.append("Edges")
            let shown = all ? t.edges : Array(t.edges.prefix(listLimit))
            var rows = [["#", "name", "from node", "to node", "length", "vertices", "routes"]]
            for e in shown {
                rows.append(["\(e.index)", e.name.isEmpty ? "(no name)" : e.name, "\(e.startNode)", "\(e.endNode)",
                             Text.distance(e.lengthKm * 1000), Text.grouped(e.vertices),
                             e.routes.isEmpty ? "-" : e.routes.map(String.init).joined(separator: ", ")])
            }
            out += Text.table(rows, [.right, .left, .right, .right, .right, .right, .left])
            out += more(shown.count, of: t.edges.count, "edges")
        }

        if !t.levels.isEmpty {
            out.append("")
            out.append("Levels of detail")
            var rows = [["level", "tolerance", "vertices", "share", "chunks", "bytes", "bytes/vertex"]]
            for l in t.levels {
                rows.append(["\(l.level)", Text.meters(l.toleranceM), Text.grouped(l.vertices),
                             Text.percent(l.share, of: 1), Text.grouped(l.chunks), Text.bytes(l.bytes),
                             Text.fixed(l.bytesPerVertex, 1)])
            }
            out += Text.table(rows, [.right, .right, .right, .right, .right, .right, .right])
        }

        if let m = t.map { out += MapReports.render(m, totalBytes: r.bytes) }

        out.append("")
        out.append("Sections")
        var rows: [[String]] = []
        for s in t.sections {
            // STRS and GEOM hold data without fixed-size records; their count is 0.
            rows.append([s.type, Text.grouped(s.bytes) + " bytes", s.records == 0 ? "-" : Text.plural(s.records, "record"),
                         s.critical ? "critical" : ""])
        }
        out += Text.table(rows, [.left, .right, .right, .left])

        var notes: [String] = []
        if n.pieces > 1 {
            notes.append("The trail falls apart into \(n.pieces) pieces that do not touch. When converting GPX, "
                + "tracks join only where they cross or come within the snap distance "
                + "(tvr convert --snap, default \(Text.meters(Convert.defaultSnapMeters))).")
        }
        if n.edgesWithoutRoute > 0 {
            notes.append("\(Text.plural(n.edgesWithoutRoute, "edge")) belong\(n.edgesWithoutRoute == 1 ? "s" : "") "
                + "to no route.")
        }
        if !notes.isEmpty {
            out.append("")
            out += notes.map { "note: \($0)" }
        }
        return out
    }

    static func renderGPX(_ r: FileReport, _ g: GPXReport, all: Bool) -> [String] {
        var out: [String] = []
        out.append("  \(Text.bytes(r.bytes)) GPX, \(Text.plural(g.lines.count, "track")), "
            + "\(Text.plural(g.points, "point")), \(Text.distance(g.lengthKm * 1000)), "
            + (g.hasElevation ? "with elevation" : "without elevation (or not at every point)"))
        let meta: [(String, String?)] = [("name", g.name), ("creator", g.creator), ("attribution", g.attribution),
                                        ("license", g.license)]
        var metaRows: [[String]] = []
        for (key, value) in meta {
            if let value, !value.isEmpty { metaRows.append([key, value]) }
        }
        out += Text.table(metaRows, [.left, .left])
        if let x = g.extent {
            out.append("  extent \(Text.fixed(x.south, 4)) to \(Text.fixed(x.north, 4)) latitude, "
                + "\(Text.fixed(x.west, 4)) to \(Text.fixed(x.east, 4)) longitude "
                + "(about \(Text.distance(x.widthKm * 1000)) × \(Text.distance(x.heightKm * 1000)))")
        }
        if let s = g.spacing {
            out.append("  points \(Text.meters(s.medianM)) apart (median), longest gap \(Text.meters(s.maxM))")
        }
        if !g.lines.isEmpty {
            out.append("")
            out.append("Tracks and routes")
            let shown = all ? g.lines : Array(g.lines.prefix(listLimit))
            var rows = [["#", "name", "points", "length"]]
            for (i, l) in shown.enumerated() {
                rows.append(["\(i)", l.name.isEmpty ? "(no name)" : l.name, Text.grouped(l.points),
                             Text.distance(l.lengthKm * 1000)])
            }
            out += Text.table(rows, [.right, .left, .right, .right])
            out += more(shown.count, of: g.lines.count, "tracks")
        }
        out.append("")
        if let c = g.conversion {
            let snap = c.snapMeters > 0 ? ", tracks joined within \(Text.meters(c.snapMeters))" : ""
            out.append("As .tvr (default settings\(snap)): "
                + "\(Text.bytes(c.bytes)), \(Text.percent(c.shareOfGPX, of: 1)) of the GPX")
            out.append("  \(Text.plural(c.nodes, "node")), \(Text.plural(c.edges, "edge")), "
                + "\(Text.plural(c.routes, "route")), \(Text.plural(c.junctions, "junction")), "
                + (c.pieces == 1 ? "all connected" : "\(c.pieces) separate pieces"))
        } else if let e = g.conversionError {
            out.append("As .tvr: cannot convert: \(e)")
        }
        return out
    }
}
