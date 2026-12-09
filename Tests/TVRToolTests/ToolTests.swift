import Foundation
import XCTest
@testable import TVRTool
@testable import UniversalTrailVector

private let testData = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("testdata")
private let tetonGPX = testData.appendingPathComponent("teton-crest-trail.gpx")
private let tetonTVR = testData.appendingPathComponent("teton-crest-trail.tvr")
private let tetonMapTVR = testData.appendingPathComponent("teton-crest-trail-map.tvr")
private let mapSample = testData.appendingPathComponent("map-sample")
private let prototypeGenerator = "Universal Trail Vector prototype (tools/prototype/tvr.py)"

/// Collects what the tool prints.
private final class Captured {
    private let lock = NSLock()
    private var outLines: [String] = []
    private var errLines: [String] = []

    var out: String { lock.lock(); defer { lock.unlock() }; return outLines.joined(separator: "\n") }
    var err: String { lock.lock(); defer { lock.unlock() }; return errLines.joined(separator: "\n") }

    var console: Console {
        Console(out: { [self] line in lock.lock(); outLines.append(line); lock.unlock() },
                err: { [self] line in lock.lock(); errLines.append(line); lock.unlock() })
    }
}

final class ToolTests: XCTestCase {
    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tvr-tool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A path inside the test folder; creates the parent folders.
    func path(_ relative: String) throws -> String {
        let url = folder.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url.path
    }

    func copyFixture(_ source: URL, to relative: String) throws -> String {
        let target = try path(relative)
        try FileManager.default.copyItem(atPath: source.path, toPath: target)
        return target
    }

    fileprivate func tvr(_ arguments: String...) -> (status: Int32, output: Captured) {
        let captured = Captured()
        let status = TVRTool.run(arguments, console: captured.console)
        return (status, captured)
    }

    func exists(_ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(relative).path)
    }

    // MARK: Basics

    func testHelpVersionAndUnknownCommand() {
        let version = tvr("--version")
        XCTAssertEqual(version.status, 0)
        XCTAssertTrue(version.output.out.contains("file format 0.2"), version.output.out)

        let help = tvr("convert", "--help")
        XCTAssertEqual(help.status, 0)
        XCTAssertTrue(help.output.out.contains("--out-dir"))

        XCTAssertEqual(tvr("help", "inspect").output.out, Inspect.help)
        XCTAssertEqual(tvr("frobnicate").status, 2)
        XCTAssertEqual(tvr().status, 2)
    }

    func testArgumentParsing() throws {
        let a = try Arguments(["a", "--level=2", "-o", "x.gpx", "--json", "b", "--", "--c"],
                              values: ["level", "output"], flags: ["json"], aliases: ["o": "output"])
        XCTAssertEqual(a.positional, ["a", "b", "--c"])
        XCTAssertEqual(a.string("output"), "x.gpx")
        XCTAssertEqual(try a.int("level", default: 0), 2)
        XCTAssertTrue(a.flag("json"))
        XCTAssertThrowsError(try Arguments(["--nope"], values: []))
        XCTAssertThrowsError(try Arguments(["--level"], values: ["level"]))
        XCTAssertThrowsError(try Arguments(["--json=1"], values: [], flags: ["json"]))
        XCTAssertThrowsError(try Arguments(["--level", "x"], values: ["level"]).int("level", default: 0))
        XCTAssertThrowsError(try Arguments(["--level", "9"], values: ["level"]).int("level", default: 0, in: 0 ... 5))
    }

    func testPaths() {
        XCTAssertEqual(Path.replacingExtension("a/b/trail.gpx", with: "tvr"), "a/b/trail.tvr")
        XCTAssertEqual(Path.replacingExtension("trail.v2.GPX", with: "tvr"), "trail.v2.tvr")
        XCTAssertEqual(Path.replacingExtension("noext", with: "tvr"), "noext.tvr")
        XCTAssertEqual(Path.fileExtension("x/Trail.GPX"), "gpx")
        XCTAssertEqual(Path.fileExtension(".hidden"), "")
        XCTAssertEqual(Path.join("dir/", "a.gpx"), "dir/a.gpx")
        XCTAssertEqual(Text.grouped(1_234_567), "1,234,567")
        XCTAssertEqual(Text.grouped(-1000), "-1,000")
        XCTAssertEqual(Text.grouped(999), "999")
    }

    // MARK: convert

    func testConvertOneFileNextToIt() throws {
        let gpx = try copyFixture(tetonGPX, to: "teton.gpx")
        let r = tvr("convert", gpx, "--generator", prototypeGenerator)
        XCTAssertEqual(r.status, 0, r.output.err)
        XCTAssertTrue(r.output.out.contains("teton.gpx → "), r.output.out)
        // Same settings as the prototype: the same bytes as the reference file.
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("teton.tvr")), try Data(contentsOf: tetonTVR))
    }

    func testOlderTwoFileFormStillWorks() throws {
        let gpx = try copyFixture(tetonGPX, to: "teton.gpx")
        let target = folder.appendingPathComponent("out/custom.tvr").path
        let r = tvr("convert", gpx, target, "--precision", "6", "--levels", "none")
        XCTAssertEqual(r.status, 0, r.output.err)
        let file = try TVRFile(contentsOf: URL(fileURLWithPath: target))
        try file.validate()
        XCTAssertEqual(file.coordinatePrecision, 6)
        XCTAssertEqual(file.levels.count, 1)

        let back = folder.appendingPathComponent("back.gpx").path
        XCTAssertEqual(tvr("togpx", target, back, "--level", "0").status, 0)
        XCTAssertEqual(try String(contentsOfFile: back, encoding: .utf8), try file.gpx(level: 0))
    }

    func testConvertFolderIntoOutDir() throws {
        _ = try copyFixture(tetonGPX, to: "in/a.gpx")
        _ = try copyFixture(tetonGPX, to: "in/sub/b.GPX")
        _ = try copyFixture(tetonGPX, to: "in/.hidden/c.gpx")
        _ = try copyFixture(tetonGPX, to: "in/._d.gpx")
        try "notes".write(toFile: try path("in/notes.txt"), atomically: true, encoding: .utf8)

        let r = tvr("convert", folder.appendingPathComponent("in").path,
                    "--out-dir", folder.appendingPathComponent("out").path, "--jobs", "2")
        XCTAssertEqual(r.status, 0, r.output.err)
        XCTAssertTrue(exists("out/a.tvr"))
        XCTAssertTrue(exists("out/sub/b.tvr"))
        XCTAssertFalse(exists("out/.hidden/c.tvr"))
        XCTAssertFalse(exists("out/._d.tvr"))
        XCTAssertTrue(r.output.out.contains("Converted 2 of 2 files"), r.output.out)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("out/a.tvr")),
                       try Data(contentsOf: folder.appendingPathComponent("out/sub/b.tvr")))

        // Back to GPX: the folder now holds .tvr files.
        let back = tvr("convert", folder.appendingPathComponent("out").path, "--to", "gpx", "--quiet")
        XCTAssertEqual(back.status, 0, back.output.err)
        XCTAssertTrue(exists("out/a.gpx"))
        XCTAssertTrue(exists("out/sub/b.gpx"))
        XCTAssertEqual(back.output.out.split(separator: "\n").count, 1, "--quiet prints only the total")
        XCTAssertTrue(back.output.out.hasPrefix("Converted 2 of 2 files"), back.output.out)
    }

    func testBatchGoesOnAfterAFailure() throws {
        let good = try copyFixture(tetonGPX, to: "good.gpx")
        let bad = try path("bad.gpx")
        try "<gpx><trk>".write(toFile: bad, atomically: true, encoding: .utf8)
        let empty = try path("empty.gpx")
        try "<gpx version=\"1.1\"><wpt lat=\"1\" lon=\"2\"/></gpx>".write(toFile: empty, atomically: true, encoding: .utf8)

        let r = tvr("convert", good, bad, empty)
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(exists("good.tvr"))
        XCTAssertFalse(exists("bad.tvr"))
        XCTAssertFalse(exists("empty.tvr"))
        XCTAssertTrue(r.output.err.contains("bad.gpx: FAILED"), r.output.err)
        XCTAssertTrue(r.output.err.contains("empty.gpx: FAILED"), r.output.err)
        XCTAssertTrue(r.output.out.contains("Converted 1 of 3 files (2 failed)"), r.output.out)
    }

    func testLevelChoiceWhenExportingGPX() throws {
        let source = try copyFixture(tetonTVR, to: "teton.tvr")
        let file = try TVRFile(contentsOf: tetonTVR)

        let r = tvr("convert", source, "-o", try path("coarse.gpx"), "--level", "2")
        XCTAssertEqual(r.status, 0, r.output.err)
        XCTAssertEqual(try String(contentsOfFile: try path("coarse.gpx"), encoding: .utf8), try file.gpx(level: 2))

        let t = tvr("convert", source, "-o", try path("tolerance.gpx"), "--tolerance", "50")
        XCTAssertEqual(t.status, 0, t.output.err)
        XCTAssertEqual(try String(contentsOfFile: try path("tolerance.gpx"), encoding: .utf8),
                       try file.gpx(level: file.level(forTolerance: 50)))

        let missing = tvr("convert", source, "--level", "99")
        XCTAssertEqual(missing.status, 1)
        XCTAssertTrue(missing.output.err.contains("does not exist"), missing.output.err)
    }

    func testMistakesAreCaughtBeforeWriting() throws {
        let a = try copyFixture(tetonGPX, to: "a.gpx")
        let b = try copyFixture(tetonGPX, to: "b/a.gpx")
        let out = folder.appendingPathComponent("out").path

        let clash = tvr("convert", a, b, "--out-dir", out)
        XCTAssertEqual(clash.status, 2)
        XCTAssertTrue(clash.output.err.contains("would both be written"), clash.output.err)
        XCTAssertFalse(exists("out"))

        XCTAssertEqual(tvr("convert", a, b, "-o", try path("x.tvr")).status, 2)
        XCTAssertEqual(tvr("convert", try path("missing.gpx")).status, 2)
        XCTAssertEqual(tvr("convert", a, "--precision", "9").status, 2)
        XCTAssertEqual(tvr("convert", a, "--levels", "40,10").status, 2)
        XCTAssertEqual(tvr("convert", a, "--to", "gpx").status, 2)
        XCTAssertEqual(tvr("convert", a, "-o", a).status, 2)
        XCTAssertFalse(exists("a.tvr"))
    }

    func testUnnamedGPXIsNamedAfterItsFile() throws {
        let gpx = try path("Bear Lake loop.gpx")
        try """
        <gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1">
          <trk><name>Day 1</name><trkseg><trkpt lat="44.0" lon="-110.0"/><trkpt lat="44.01" lon="-110.0"/></trkseg></trk>
          <trk><name>Day 2</name><trkseg><trkpt lat="44.01" lon="-110.0"/><trkpt lat="44.02" lon="-110.01"/></trkseg></trk>
        </gpx>
        """.write(toFile: gpx, atomically: true, encoding: .utf8)
        let r = tvr("convert", gpx)
        XCTAssertEqual(r.status, 0, r.output.err)
        let file = try TVRFile(contentsOf: folder.appendingPathComponent("Bear Lake loop.tvr"))
        XCTAssertEqual(file.fileTag("name"), "Bear Lake loop")
        XCTAssertEqual(file.routes.count, 1)
        XCTAssertEqual(file.string(file.routes[0].name), "Bear Lake loop")
        XCTAssertEqual(file.string(file.edges[0].name), "Day 1")
    }

    func testSideTrailsAreJoinedUnlessSnapIsZero() throws {
        // A main trail and a side trail that starts 5 m beside its middle.
        let gpx = try path("side.gpx")
        var xml = "<gpx version=\"1.1\"><trk><name>Main</name><trkseg>"
        for k in 0 ... 40 { xml += "<trkpt lat=\"\(String(format: "%.4f", 43.0 + 0.0005 * Double(k)))\" lon=\"-110.0\"/>" }
        xml += "</trkseg></trk><trk><name>Side</name><trkseg>"
        for k in 0 ... 9 {
            xml += "<trkpt lat=\"43.0103\" lon=\"\(String(format: "%.7f", -109.9999386 + 0.001 * Double(k)))\"/>"
        }
        try (xml + "</trkseg></trk></gpx>").write(toFile: gpx, atomically: true, encoding: .utf8)

        let joined = tvr("convert", gpx, "-o", try path("joined.tvr"))
        XCTAssertEqual(joined.status, 0, joined.output.err)
        XCTAssertTrue(joined.output.out.contains("3 edges, 2 routes, 1 junction"), joined.output.out)
        let apart = tvr("convert", gpx, "-o", try path("apart.tvr"), "--snap", "0")
        XCTAssertEqual(apart.status, 0, apart.output.err)
        XCTAssertTrue(apart.output.out.contains("2 edges, 2 routes,"), apart.output.out)
        XCTAssertFalse(apart.output.out.contains("junction"), apart.output.out)

        let preview = tvr("inspect", gpx)
        XCTAssertTrue(preview.output.out.contains("1 junction, all connected"), preview.output.out)
        XCTAssertTrue(tvr("inspect", gpx, "--snap", "0").output.out.contains("2 separate pieces"))
        XCTAssertEqual(tvr("convert", gpx, "--snap", "5000").status, 2)
    }

    func testGPXExportCountsWrittenPoints() throws {
        let source = try copyFixture(tetonTVR, to: "teton.tvr")
        let r = tvr("convert", source, "--level", "2")
        XCTAssertEqual(r.status, 0, r.output.err)
        let written = try String(contentsOfFile: try path("teton.gpx"), encoding: .utf8)
        let points = written.components(separatedBy: "<trkpt ").count - 1
        XCTAssertTrue(r.output.out.contains(", \(points) points"), "\(points) points expected in \(r.output.out)")
    }

    func testSynthKeepsMetadataAndRefusesTrailsPastThePole() throws {
        let source = try copyFixture(tetonGPX, to: "teton.gpx")
        let r = tvr("synth", source, try path("long.tvr"), "--copies", "2", "--gpx-out", try path("long.gpx"))
        XCTAssertEqual(r.status, 0, r.output.err)
        let doc = try GPXDocument(contentsOf: folder.appendingPathComponent("long.gpx"))
        XCTAssertEqual(doc.name, "Synthetic long trail (2 copies of Teton Crest Trail — day plan)")
        XCTAssertEqual(doc.attribution, "OpenStreetMap contributors")
        XCTAssertEqual(doc.license, "https://opendatacommons.org/licenses/odbl/1-0/")

        let polar = try path("polar.gpx")
        try """
        <gpx version="1.1"><trk><trkseg><trkpt lat="89.0" lon="0"/><trkpt lat="89.5" lon="0.5"/></trkseg></trk></gpx>
        """.write(toFile: polar, atomically: true, encoding: .utf8)
        let refused = tvr("synth", polar, try path("polar.tvr"), "--copies", "4")
        XCTAssertEqual(refused.status, 1)
        XCTAssertTrue(refused.output.err.contains("beyond the pole"), refused.output.err)
        XCTAssertFalse(exists("polar.tvr"))
    }

    // MARK: inspect

    func testInspectTVR() throws {
        let r = tvr("inspect", tetonTVR.path)
        XCTAssertEqual(r.status, 0, r.output.err)
        for expected in ["VALID", "Network:", "Routes", "Levels of detail", "Sections", "all connected"] {
            XCTAssertTrue(r.output.out.contains(expected), "missing \(expected) in\n\(r.output.out)")
        }
        let strings = r.output.out.split(separator: "\n").first { $0.hasPrefix("  STRS") }
        XCTAssertTrue(strings?.contains(" -  critical") == true, String(strings ?? "no STRS line"))

        let json = tvr("info", tetonTVR.path, "--json")
        XCTAssertEqual(json.status, 0)
        XCTAssertTrue(json.output.out.contains("\"junctions\" : "), json.output.out)
        let report = try JSONDecoder().decode(FileReport.self, from: Data(json.output.out.utf8))
        XCTAssertTrue(report.valid)
        XCTAssertEqual(report.type, "tvr")
        let file = try TVRFile(contentsOf: tetonTVR)
        let network = try XCTUnwrap(report.tvr?.network)
        XCTAssertEqual(network.nodes, file.nodes.count)
        XCTAssertEqual(network.edges, file.edges.count)
        XCTAssertEqual(network.junctions, 0)
        XCTAssertEqual(network.pieces, 1)
        XCTAssertEqual(report.tvr?.levels.count, file.levels.count)
        XCTAssertEqual(report.tvr?.levels.first?.vertices, file.summary(level: 0).vertices)
        let route = try XCTUnwrap(report.tvr?.routes.first)
        XCTAssertEqual(route.lengthKm, Double(file.routes[0].lengthMM) / 1e6, accuracy: 0.001)
    }

    func testInspectFindsJunctionsAlternatesAndLooseEnds() throws {
        func line(_ a: (Double, Double, Double), _ b: (Double, Double, Double), bend: Double = 0) -> [TrailNetwork.Point] {
            (0 ... 25).map { i in
                let t = Double(i) / 25
                return (longitude: a.0 + (b.0 - a.0) * t + bend * sin(.pi * t), latitude: a.1 + (b.1 - a.1) * t,
                        elevation: a.2 + (b.2 - a.2) * t)
            }
        }
        let s = (-110.00, 43.00, 2000.0), j = (-110.00, 43.01, 2100.0)
        let e = (-110.00, 43.03, 2250.0), f = (-109.98, 43.02, 2050.0)
        let net = try TrailNetwork()
        let trunk = try XCTUnwrap(net.addLine(line(s, j), name: "Trunk"))
        let west = try XCTUnwrap(net.addLine(line(j, e, bend: -0.003), name: "West"))
        let east = try XCTUnwrap(net.addLine(line(j, e, bend: 0.003), name: "East"))
        let branch = try XCTUnwrap(net.addLine(line(j, f), name: "Branch"))
        // A piece of trail that touches nothing else, as when GPX lines do not meet exactly.
        _ = try XCTUnwrap(net.addLine(line((-109.90, 43.00, 2000), (-109.90, 43.01, 2000)), name: "Loose"))
        let main = net.addRoute(name: "Main", entries: [.init(edge: trunk), .init(edge: west)])
        net.addRoute(name: "East alternate", entries: [.init(edge: east)], alternateOf: main, role: .detour)
        net.addRoute(name: "North branch", entries: [.init(edge: trunk), .init(edge: branch)])
        let group = net.addRoute(name: "Side trips", entries: [], role: .group)
        net.addRoute(name: "Hut and back", entries: [.init(edge: branch), .init(edge: west, gapBefore: true)],
                     alternateOf: main, role: .access, partOf: group)
        let networkPath = try path("network.tvr")
        try net.serialize().write(to: URL(fileURLWithPath: networkPath))

        let file = try TVRFile(contentsOf: URL(fileURLWithPath: networkPath))
        let report = Reports.tvr(file, geometry: try file.validate())
        XCTAssertEqual(report.network.junctions, 1)
        XCTAssertEqual(report.network.pieces, 2)
        XCTAssertEqual(report.network.openEnds, 4) // start, branch end, both ends of the loose piece
        XCTAssertEqual(report.network.edgesWithoutRoute, 1)
        XCTAssertEqual(report.junctions.first?.edges, 4)
        XCTAssertEqual(report.junctions.first?.routes, [0, 1, 2, 4])
        XCTAssertEqual(report.junctions.first?.position, Position(longitude: j.0, latitude: j.1))
        XCTAssertEqual(report.routes[0].alternates, [1, 4])
        XCTAssertEqual(report.routes[1].alternateOf, 0)
        XCTAssertEqual(report.routes[1].joinsParent, true)
        XCTAssertEqual(report.routes[0].junctions, 1)
        XCTAssertEqual(report.routes[1].role, "detour")
        XCTAssertNil(report.routes[0].role)
        XCTAssertEqual(report.routes[3].parts, [4])
        XCTAssertEqual(report.routes[3].edges, 0)
        XCTAssertEqual(report.routes[4].partOf, 3)
        XCTAssertEqual(report.routes[4].gaps, 1)
        XCTAssertEqual(report.network.lengthKm, report.edges.reduce(0) { $0 + $1.lengthKm }, accuracy: 0.01)

        let r = tvr("inspect", networkPath, "--edges")
        XCTAssertEqual(r.status, 0, r.output.err)
        for expected in ["1 junction", "2 separate pieces", "alternate of 0", "Junctions", "Edges", "Loose",
                         "note: The trail falls apart", "detour", "group; routes: 4", "access; alternate of 0; part of 3; 1 gap"] {
            XCTAssertTrue(r.output.out.contains(expected), "missing \(expected) in\n\(r.output.out)")
        }
    }

    func testInspectGPXShowsTracksAndConversion() throws {
        let r = tvr("inspect", tetonGPX.path, "--json")
        XCTAssertEqual(r.status, 0, r.output.err)
        let report = try JSONDecoder().decode(FileReport.self, from: Data(r.output.out.utf8))
        let gpx = try XCTUnwrap(report.gpx)
        XCTAssertEqual(gpx.points, 2733)
        XCTAssertEqual(gpx.lines.count, 4)
        XCTAssertTrue(gpx.hasElevation)
        XCTAssertEqual(gpx.conversion?.routes, 1)
        XCTAssertEqual(gpx.conversion?.pieces, 1)

        let text = tvr("inspect", tetonGPX.path)
        XCTAssertTrue(text.output.out.contains("Tracks and routes"), text.output.out)
        XCTAssertTrue(text.output.out.contains("As .tvr (default settings"), text.output.out)
    }

    func testInspectReportsBrokenFiles() throws {
        let garbage = try path("garbage.tvr")
        try Data("not a trail".utf8).write(to: URL(fileURLWithPath: garbage))
        var corrupt = try Data(contentsOf: tetonTVR)
        corrupt[corrupt.count - 10] ^= 0xFF
        let damaged = try path("damaged.tvr")
        try corrupt.write(to: URL(fileURLWithPath: damaged))

        let r = tvr("inspect", garbage, damaged, tetonTVR.path)
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.output.out.contains("INVALID"), r.output.out)

        let json = tvr("inspect", garbage, tetonTVR.path, "--json")
        let reports = try JSONDecoder().decode([FileReport].self, from: Data(json.output.out.utf8))
        XCTAssertEqual(reports.map(\.valid), [false, true])
        XCTAssertNotNil(reports[0].error)
    }

    // MARK: Map layers

    func testMapCommandWritesWhatThePrototypeWrites() throws {
        let out = try path("maps/string-lake.tvr")
        // Without junctions the trail stays as it is, as in the prototype.
        let r = tvr("map", tetonTVR.path, mapSample.appendingPathComponent("manifest.json").path, "-o", out,
                    "--junctions", "0")
        XCTAssertEqual(r.status, 0, r.output.err)
        XCTAssertTrue(r.output.out.contains("7 layers"), r.output.out)
        let written = try Data(contentsOf: URL(fileURLWithPath: out))
        let expected = try Data(contentsOf: mapSample.appendingPathComponent("string-lake.tvr"))
        let reference = try TVRFile(data: expected)
        if let map = reference.map, let i = map.tiles.firstIndex(where: { $0.compression == MapFormat.compressionZlib }) {
            let t = map.tiles[i], start = map.dataRange.lowerBound + t.dataOffset
            if Zlib.compress(try reference.mapTilePayload(i)) == Array(expected[start ..< start + t.dataLength]) {
                XCTAssert(written == expected, "tvr map does not write the prototype's bytes")
            } else { // another zlib: same tiles, other streams
                let f = try TVRFile(data: written)
                XCTAssertEqual(f.map?.tiles.count, map.tiles.count)
                for k in map.tiles.indices { XCTAssertEqual(try f.mapTilePayload(k), try reference.mapTilePayload(k)) }
            }
        }

        // The older form with the output as third argument, replacing a map, and
        // junctions with the paths of the map (on by default).
        let again = try path("maps/again.tvr")
        let j = tvr("map", out, mapSample.appendingPathComponent("manifest.json").path, again)
        XCTAssertEqual(j.status, 0, j.output.err)
        XCTAssertTrue(j.output.out.contains("with paths and roads of the map"), j.output.out)
        let withJunctions = try TVRFile(contentsOf: URL(fileURLWithPath: again))
        XCTAssertEqual(withJunctions.map?.layers.count, 7)
        XCTAssertGreaterThan(withJunctions.nodes.count, reference.nodes.count)
        let inspected = tvr("inspect", again)
        XCTAssertEqual(inspected.status, 0, inspected.output.out)
        XCTAssertTrue(inspected.output.out.contains("with side paths (nodes tagged junction=yes)"), inspected.output.out)

        XCTAssertEqual(tvr("map", tetonTVR.path, mapSample.appendingPathComponent("manifest.json").path).status, 2)
        XCTAssertEqual(tvr("map", tetonTVR.path).status, 2)
        let missing = tvr("map", tetonTVR.path, try path("nothing.json"), "-o", try path("x.tvr"))
        XCTAssertEqual(missing.status, 1)
        XCTAssertFalse(exists("x.tvr"))
    }

    func testInspectShowsMapLayersAndSources() throws {
        let r = tvr("inspect", tetonMapTVR.path)
        XCTAssertEqual(r.status, 0, r.output.err + r.output.out)
        for expected in ["Map: 8 layers", "Elevation", "Land cover", "Fire perimeters", "1,245,459 cells",
                         "Map sources", "© OpenStreetMap contributors", "MDAT"] {
            XCTAssertTrue(r.output.out.contains(expected), "missing \(expected) in\n\(r.output.out)")
        }
        let json = tvr("inspect", tetonMapTVR.path, "--json")
        let report = try JSONDecoder().decode(FileReport.self, from: Data(json.output.out.utf8))
        XCTAssertTrue(report.valid)
        XCTAssertEqual(report.warnings, [])
        let map = try XCTUnwrap(report.tvr?.map)
        XCTAssertEqual(map.sources.count, 5)
        XCTAssertEqual(map.layers.map(\.kind), ["elevation", "classes", "areas", "areas", "lines", "lines", "lines",
                                                "points"])
        XCTAssertEqual(map.layers[0].perLevel, [1_245_459, 79104, 5254])
        XCTAssertEqual(map.layers[0].stepM, 1)
        XCTAssertEqual(map.layers[1].classes.count, 37)
        XCTAssertEqual(map.layers[6].tolerancesM, [1, 10]) // paths
        XCTAssertEqual(map.layers.reduce(0) { $0 + $1.bytes }, 533_832)

        // Without a map there is no map entry.
        let plain = tvr("inspect", tetonTVR.path, "--json")
        XCTAssertNil(try JSONDecoder().decode(FileReport.self, from: Data(plain.output.out.utf8)).tvr?.map)
    }
}
