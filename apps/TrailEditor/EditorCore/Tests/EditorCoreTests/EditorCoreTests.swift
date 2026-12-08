import XCTest
@testable import EditorCore

final class EditorCoreTests: XCTestCase {
    static let repo: URL = {
        var u = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { u.deleteLastPathComponent() }
        return u
    }()

    func testdata(_ name: String) throws -> Data {
        try Data(contentsOf: Self.repo.appendingPathComponent("testdata").appendingPathComponent(name))
    }

    func teton() throws -> TrailNetwork {
        try PrototypeCodec().importGPX(testdata("teton-crest-trail.gpx"), options: GPXImportOptions())
    }

    /// Writes a file for the cross-check with the Python prototype in CI.
    func export(_ data: Data, _ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["EDITORCORE_EXPORT_DIR"] else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    // MARK: Basics

    func testCRCAndVarint() {
        XCTAssertEqual(CRC32.checksum(Array("123456789".utf8)), 0xCBF4_3926)
        var w = ByteWriter()
        for v: Int32 in [0, -1, 1, -2, 300, -300, .max, .min] { w.zigzag(v) }
        let r = ByteReader(w.bytes)
        var pos = 0
        for v: Int32 in [0, -1, 1, -2, 300, -300, .max, .min] {
            XCTAssertEqual(try r.zigzag(&pos, end: w.count), v)
        }
        XCTAssertEqual(pos, w.count)
    }

    func testDistanceMatchesSpecFormula() {
        // one degree of latitude at the equator, close to 110.574 km
        let d = Geodesy.distance(lon1: 0, lat1: 0, lon2: 0, lat2: 1)
        XCTAssertEqual(d, 110_574, accuracy: 5)
    }

    // MARK: GPX

    func testImportTeton() throws {
        let net = try teton()
        XCTAssertEqual(net.edges.count, 4)
        XCTAssertEqual(net.nodes.count, 5)
        XCTAssertEqual(net.routes.count, 1)
        XCTAssertTrue(net.hasElevation)
        XCTAssertEqual(net.tags["attribution"], "OpenStreetMap contributors")
        XCTAssertEqual(net.problems(), [])
        XCTAssertEqual(net.length(of: net.routes[0]) / 1000, 57.4, accuracy: 0.2)
    }

    func testGPXExportRoundTrip() throws {
        let net = try teton()
        let gpx = try PrototypeCodec().exportGPX(net)
        let doc = try GPXParser.parse(gpx)
        XCTAssertEqual(doc.lines.count, 1)
        XCTAssertEqual(doc.lines[0].points.count, net.points(of: net.routes[0]).count)
        XCTAssertEqual(doc.attribution, "OpenStreetMap contributors")
    }

    // MARK: .tvr

    func testReadPrototypeFile() throws {
        let data = try testdata("teton-crest-trail.tvr")
        let res = try PrototypeCodec().readTVR(data)
        XCTAssertEqual(res.network.edges.count, 4)
        XCTAssertEqual(res.network.routes.count, 1)
        XCTAssertEqual(res.info.levels.map(\.vertexCount), [2113, 598, 194, 63, 18, 8])
        XCTAssertEqual(res.options.levelTolerances, [10, 40, 160, 640, 2560])
        XCTAssertEqual(res.network.problems(), [])

        // writing it again with the file's own settings gives the same levels and size
        let again = try PrototypeCodec().writeTVR(res.network, options: res.options)
        let res2 = try PrototypeCodec().readTVR(again)
        XCTAssertEqual(res2.info.levels.map(\.vertexCount), [2113, 598, 194, 63, 18, 8])
        XCTAssertEqual(res2.network.edges.map(\.id), res.network.edges.map(\.id))
        XCTAssertEqual(res2.network.edges.map(\.points), res.network.edges.map(\.points))
        XCTAssertEqual(again.count, data.count)
        try export(again, "rewritten.tvr")
    }

    func testWriteReadRoundTrip() throws {
        let net = try teton()
        let data = try PrototypeCodec().writeTVR(net, options: TVRWriteOptions())
        try export(data, "teton-from-gpx.tvr")
        let res = try PrototypeCodec().readTVR(data)
        XCTAssertEqual(res.network.nodes.map(\.id).sorted(), net.nodes.map(\.id).sorted())
        XCTAssertEqual(res.network.edges.map(\.id), net.edges.map(\.id))
        XCTAssertEqual(res.network.routes.map(\.id), net.routes.map(\.id))
        XCTAssertEqual(res.network.tags, net.tags)
        // import snaps to the same 1e-5 grid, elevation is rounded to 1 m on writing
        for (a, b) in zip(res.network.edges, net.edges) {
            XCTAssertEqual(a.points.count, b.points.count)
            for (p, q) in zip(a.points, b.points) {
                XCTAssertEqual(p.lon, q.lon, accuracy: 1e-9)
                XCTAssertEqual(p.lat, q.lat, accuracy: 1e-9)
                XCTAssertEqual(p.ele!, q.ele!, accuracy: 0.51)
            }
        }
        XCTAssertLessThan(data.count, 20_000)
    }

    func testRejectsDamagedFile() throws {
        var bytes = [UInt8](try testdata("teton-crest-trail.tvr"))
        bytes[bytes.count - 10] ^= 0xFF
        XCTAssertThrowsError(try PrototypeCodec().readTVR(Data(bytes)))
    }

    // MARK: Editing

    func testSplitAndMerge() throws {
        var net = try teton()
        let e = net.edges[1]
        let routeLength = net.length(of: net.routes[0])
        let (a, b) = try net.splitEdge(e.id, at: 10)
        XCTAssertEqual(net.edges.count, 5)
        XCTAssertEqual(net.nodes.count, 6)
        XCTAssertEqual(net.routes[0].entries.map(\.edge)[1...2], [a, b])
        XCTAssertEqual(net.problems(), [])
        XCTAssertEqual(net.length(of: net.routes[0]), routeLength, accuracy: 0.001)

        let node = net.edge(a)!.end
        let merged = try net.mergeEdges(at: node)
        XCTAssertEqual(net.edges.count, 4)
        XCTAssertEqual(net.edge(merged)!.points, e.points)
        XCTAssertEqual(net.problems(), [])
        let data = try PrototypeCodec().writeTVR(net, options: TVRWriteOptions())
        XCTAssertNoThrow(try PrototypeCodec().readTVR(data))
    }

    func testMergeDayStages() throws {
        var net = try teton()
        // join all four day stages into one edge
        for _ in 0..<3 {
            let inner = net.nodes.first { net.degree(of: $0.id) == 2 }!
            try net.mergeEdges(at: inner.id)
        }
        XCTAssertEqual(net.edges.count, 1)
        XCTAssertEqual(net.routes[0].entries.count, 1)
        XCTAssertEqual(net.problems(), [])
    }

    func testMergeRefusedAtRouteEnd() throws {
        var net = try teton()
        let r = net.routes[0]
        let (_, _) = try net.splitEdge(net.edges[0].id, at: 5)
        // a second route that ends at the new node
        let firstPart = net.routes[0].entries[0].edge
        try net.addRoute(name: "Stichweg", edge: firstPart)
        let node = net.edge(firstPart)!.end
        XCTAssertThrowsError(try net.mergeEdges(at: node))
        XCTAssertEqual(net.route(r.id)!.entries.count, 5)
    }

    func testReverseKeepsRoute() throws {
        var net = try teton()
        let id = net.edges[2].id
        try net.reverseEdge(id)
        XCTAssertEqual(net.problems(), [])
        XCTAssertTrue(net.routes[0].entries[2].reversed)
        let data = try PrototypeCodec().writeTVR(net, options: TVRWriteOptions())
        try export(data, "teton-reversed.tvr")
    }

    func testDeleteEdgeSplitsRoute() throws {
        var net = try teton()
        try net.deleteEdge(net.edges[1].id)
        XCTAssertEqual(net.routes.count, 2)
        XCTAssertEqual(net.routes.map(\.entries.count), [1, 2])
        XCTAssertEqual(net.problems(), [])
    }

    func testCutSection() throws {
        var net = try teton()
        let id = net.edges[0].id
        let n = net.edges[0].points.count
        try net.cutSection(edge: id, from: 10, to: 20)
        XCTAssertEqual(net.edges.count, 5)
        XCTAssertEqual(net.routes.count, 2)
        XCTAssertEqual(net.edges[0].points.count + net.edges[1].points.count, n - 9)
        XCTAssertEqual(net.problems(), [])
    }

    func testMoveVertexAndNode() throws {
        var net = try teton()
        let e = net.edges[0]
        var c = e.points[3]
        c.lat += 0.0001
        c.ele = nil
        try net.moveVertex(edge: e.id, index: 3, to: c)
        XCTAssertEqual(net.edges[0].points[3].lat, c.lat)
        XCTAssertEqual(net.edges[0].points[3].ele, e.points[3].ele)
        // moving the shared end moves the start of the next edge too
        var end = e.points.last!
        end.lon += 0.0001
        try net.moveVertex(edge: e.id, index: e.points.count - 1, to: end)
        XCTAssertEqual(net.edges[1].points[0].lon, end.lon)
        XCTAssertEqual(net.problems(), [])
    }

    func testAlternateAndAppend() throws {
        var net = try teton()
        var other = try teton()
        other.routes[0].name = "Kopie"
        net.append(other)
        // identical geometry: nodes are joined, edges are added
        XCTAssertEqual(net.nodes.count, 5)
        XCTAssertEqual(net.edges.count, 8)
        XCTAssertEqual(net.routes.count, 2)
        try net.setAlternate(net.routes[1].id, of: net.routes[0].id)
        XCTAssertThrowsError(try net.setAlternate(net.routes[0].id, of: net.routes[1].id))
        let data = try PrototypeCodec().writeTVR(net, options: TVRWriteOptions())
        let back = try PrototypeCodec().readTVR(data).network
        XCTAssertEqual(back.routes[1].alternateOf, back.routes[0].id)
        try export(data, "teton-with-alternate.tvr")
    }

    func testLOD() throws {
        let net = try teton()
        let cache = LODCache()
        let counts = cache.counts(for: net)
        XCTAssertEqual(counts.first!.vertices, net.vertexCount)
        XCTAssertTrue(zip(counts, counts.dropFirst()).allSatisfy { $0.vertices >= $1.vertices })
        XCTAssertEqual(DisplayLevels.tolerance(metersPerPoint: 50), 40)
        XCTAssertEqual(DisplayLevels.tolerance(metersPerPoint: 3), 0)
    }
}
