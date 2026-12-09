import Foundation
import XCTest
@testable import UniversalTrailVector

let testData = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("testdata")
let tetonGPX = testData.appendingPathComponent("teton-crest-trail.gpx")
let tetonTVR = testData.appendingPathComponent("teton-crest-trail.tvr")
let prototypeGenerator = "Universal Trail Vector prototype (tools/prototype/tvr.py)"

final class BinaryTests: XCTestCase {
    func testCRC32KnownValue() {
        XCTAssertEqual(CRC32.checksum(Array("123456789".utf8)), 0xCBF4_3926)
        let a = Array("1234".utf8), b = Array("56789".utf8)
        XCTAssertEqual(CRC32.checksum(b, continuing: CRC32.checksum(a)), 0xCBF4_3926)
    }

    func testZigzagVarintRoundTrip() throws {
        let values: [Int32] = [0, -1, 1, -2, 63, -64, 64, 8191, -8192, 1_800_000_000, -1_800_000_000, .max, .min]
        var out: [UInt8] = []
        for v in values { appendVarint(&out, zigzagEncode(v)) }
        XCTAssertEqual(zigzagEncode(-1), 1)
        XCTAssertEqual(zigzagEncode(1), 2)
        var pos = 0
        try out.withUnsafeBytes { raw in
            for v in values {
                let u = try readVarint(raw, &pos, end: raw.count)
                XCTAssertEqual(zigzagDecode(u), v)
            }
        }
        XCTAssertEqual(pos, out.count)
    }

    func testOverlongVarintRejected() {
        let bytes: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0x1F]
        var pos = 0
        let threw: Bool = bytes.withUnsafeBytes { raw in
            do {
                _ = try readVarint(raw, &pos, end: raw.count)
                return false
            } catch {
                return true
            }
        }
        XCTAssertTrue(threw)
    }

    func testSegmentDistanceMatchesPrototype() {
        XCTAssertEqual(Geodesy.segmentDistance(lon1: -110.931986, lat1: 43.548091, lon2: -110.931952, lat2: 43.548230),
                       15.685894171200047, accuracy: 1e-9)
        XCTAssertEqual(Geodesy.segmentDistance(lon1: 179.9999, lat1: -16.5, lon2: -179.9999, lat2: -16.5),
                       21.35283097278349, accuracy: 1e-9)
    }
}

final class ReaderTests: XCTestCase {
    func testReadsPrototypeFile() throws {
        let file = try TVRFile(contentsOf: tetonTVR)
        let v = try file.validate()
        XCTAssertEqual(file.versionMajor, 0)
        XCTAssertEqual(file.versionMinor, 2)
        XCTAssertEqual(file.coordinatePrecision, 5)
        XCTAssertTrue(file.hasElevation)
        XCTAssertEqual(file.nodes.count, 5)
        XCTAssertEqual(file.edges.count, 4)
        XCTAssertEqual(file.routes.count, 1)
        XCTAssertEqual(file.routes[0].lengthMM, 57_413_791)
        XCTAssertEqual(file.routes[0].ascentDM, 22450)
        XCTAssertEqual(file.routes[0].descentDM, 28650)
        XCTAssertEqual(file.routes[0].id, 3_963_969_634_637_324_450)
        XCTAssertEqual(file.edges.map(\.lengthMM), [16_677_877, 8_757_836, 14_175_370, 17_802_708])
        XCTAssertEqual(v.vertices.map { $0.reduce(0) { $0 + $1.count } }, [2113, 63, 18, 8])
        XCTAssertEqual(v.vertices[0][2][100], GridPoint(x: -11_085_107, y: 4_372_558, z: 3195))
        XCTAssertEqual(v.cumulativeMeters[2][100], 2233.2419036090305, accuracy: 1e-6)
        XCTAssertEqual(file.fileTag("attribution"), "OpenStreetMap contributors")
        XCTAssertEqual(file.string(file.routes[0].name), "Teton Crest Trail — day plan")
        XCTAssertTrue(file.warnings.isEmpty, "\(file.warnings)")
    }

    func testLevelChoice() throws {
        let file = try TVRFile(contentsOf: tetonTVR)
        XCTAssertEqual(file.level(forTolerance: 0.5), 0)
        XCTAssertEqual(file.level(forTolerance: 100), 0)
        XCTAssertEqual(file.level(forTolerance: 200), 1)
        XCTAssertEqual(file.level(forTolerance: 1000), 2)
        XCTAssertEqual(file.level(forTolerance: 100_000), file.levels.count - 1)
    }

    func testLevelSummary() throws {
        var o = GPXConversionOptions()
        o.write.maxChunkVertices = 100 // several chunks per edge
        let (net, _) = try TrailNetwork.fromGPX(GPXDocument(contentsOf: tetonGPX), options: o)
        for data in [try net.serialize(options: o.write), try Data(contentsOf: tetonTVR)] {
            let file = try TVRFile(data: data)
            let v = try file.validate()
            for li in file.levels.indices {
                let s = file.summary(level: li)
                XCTAssertEqual(s.vertices, v.vertices[li].reduce(0) { $0 + $1.count })
                XCTAssertEqual(s.chunks, file.levels[li].chunkCount)
                XCTAssertEqual(s.payloadBytes, file.levels[li].chunkRange.reduce(0) { $0 + file.chunks[$1].geomLength })
            }
        }
        XCTAssertEqual(try TVRFile(contentsOf: tetonTVR).summary(level: 1).tolerance, 160)
    }

    func testCorruptionDetected() throws {
        var bytes = [UInt8](try Data(contentsOf: tetonTVR))
        bytes[bytes.count - 3] ^= 0x40
        XCTAssertThrowsError(try TVRFile(data: Data(bytes))) { error in
            XCTAssertTrue("\(error)".contains("CRC"), "\(error)")
        }
    }

    func testWrongMajorVersionRejected() throws {
        var bytes = [UInt8](try Data(contentsOf: tetonTVR))
        bytes[8] = 1
        XCTAssertThrowsError(try TVRFile(data: Data(bytes)))
    }

    func testUnknownDraftVersionRejected() throws {
        var bytes = [UInt8](try Data(contentsOf: tetonTVR))
        bytes[10] = 3
        resealHeader(&bytes)
        XCTAssertThrowsError(try TVRFile(data: Data(bytes))) {
            XCTAssertEqual("\($0)", "unsupported draft version 0.3")
        }
    }

    /// A 0.1 file has no gap bit: its route entries hold the edge index in e >> 1.
    func testReadsVersion01() throws {
        let original = try Data(contentsOf: tetonTVR)
        let new = try TVRFile(data: original)
        var bytes = [UInt8](original)
        patchSection(&bytes, "RTEL") { data in
            for i in stride(from: 0, to: data.count, by: 4) {
                let v = UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24
                XCTAssertEqual(v & 2, 0)
                let old = (v >> 2) << 1 | (v & 1)
                for k in 0 ..< 4 { data[i + k] = UInt8(old >> (8 * UInt32(k)) & 0xFF) }
            }
        }
        bytes[10] = 1
        resealHeader(&bytes)
        let old = try TVRFile(data: Data(bytes))
        try old.validate()
        XCTAssertEqual(old.versionMinor, 1)
        XCTAssertEqual(old.routeEntries, new.routeEntries)
        XCTAssertEqual(old.routes[0].role, .none)
        XCTAssertNil(old.routes[0].partOf)
    }
}

/// Recomputes the header CRC after a change to the header or section table.
func resealHeader(_ bytes: inout [UInt8]) {
    let count = Int(bytes[24]) | Int(bytes[25]) << 8
    let crc = CRC32.checksum(Array(bytes[0 ..< 60]) + Array(bytes[64 ..< 64 + 32 * count]))
    for k in 0 ..< 4 { bytes[60 + k] = UInt8(crc >> (8 * UInt32(k)) & 0xFF) }
}

/// Lets `change` edit a section's bytes in place, then fixes its CRC and the header CRC.
func patchSection(_ bytes: inout [UInt8], _ type: String, _ change: (inout [UInt8]) -> Void) {
    let count = Int(bytes[24]) | Int(bytes[25]) << 8
    func u64(_ o: Int) -> Int { (0 ..< 8).reduce(0) { $0 | Int(bytes[o + $1]) << (8 * $1) } }
    for i in 0 ..< count {
        let pos = 64 + 32 * i
        guard Array(bytes[pos ..< pos + 4]) == Array(type.utf8) else { continue }
        let off = u64(pos + 8), length = u64(pos + 16)
        var data = Array(bytes[off ..< off + length])
        change(&data)
        bytes.replaceSubrange(off ..< off + length, with: data)
        let crc = CRC32.checksum(data)
        for k in 0 ..< 4 { bytes[pos + 24 + k] = UInt8(crc >> (8 * UInt32(k)) & 0xFF) }
    }
    resealHeader(&bytes)
}

final class NavigationTests: XCTestCase {
    func testNearestPositionAndRouteDistance() throws {
        let file = try TVRFile(contentsOf: tetonTVR)
        let v = try file.validate()
        let vertex = v.vertices[0][2][100]
        let (lon, lat) = file.degrees(vertex)
        let north = 15.0 / Geodesy.metersPerDegree(latitude: lat).lat
        let pos = try XCTUnwrap(try file.nearestPosition(longitude: lon, latitude: lat + north, radius: 100))
        XCTAssertEqual(pos.edge, 2)
        XCTAssertLessThanOrEqual(pos.offTrail, 15.01)
        XCTAssertEqual(pos.distance, v.cumulativeMeters[2][100], accuracy: 15.5)

        let exact = try XCTUnwrap(try file.nearestPosition(longitude: lon, latitude: lat, radius: 50))
        XCTAssertEqual(exact.offTrail, 0, accuracy: 1e-6)
        XCTAssertEqual(exact.distance, v.cumulativeMeters[2][100], accuracy: 1e-3)

        let before = Double(file.edges[0].lengthMM + file.edges[1].lengthMM) / 1000
        XCTAssertEqual(file.routeDistances(route: 0, to: exact), [before + exact.distance])
        XCTAssertEqual(file.routes(usingEdge: 2), [0])

        XCTAssertNil(try file.nearestPosition(longitude: lon + 1, latitude: lat, radius: 200))
    }
}

final class WriterTests: XCTestCase {
    func testConvertMatchesPrototypeByteForByte() throws {
        var o = GPXConversionOptions()
        o.generator = prototypeGenerator
        let (net, warnings) = try TrailNetwork.fromGPX(try GPXDocument(contentsOf: tetonGPX), options: o)
        XCTAssertTrue(warnings.isEmpty)
        let swift = [UInt8](try net.serialize(options: o.write))
        let python = [UInt8](try Data(contentsOf: tetonTVR))
        if swift != python {
            let first = zip(swift, python).enumerated().first { $0.element.0 != $0.element.1 }?.offset
            XCTFail("files differ: Swift \(swift.count) bytes, Python \(python.count) bytes, first difference at "
                + "\(first.map { String($0) } ?? "end")")
        }
    }

    func testLosslessKeepsEveryPoint() throws {
        let gpx = try GPXDocument(contentsOf: tetonGPX)
        var o = GPXConversionOptions()
        o.coordinatePrecision = 6
        o.elevationPrecision = 1
        o.simplifyMeters = 0
        o.write.simplifyMeters = 0
        o.write.levelTolerances = []
        let (net, _) = try TrailNetwork.fromGPX(gpx, options: o)
        let file = try TVRFile(data: try net.serialize(options: o.write))
        let v = try file.validate()
        let expected = gpx.lines.flatMap(\.points).map {
            GridPoint(x: Int32(roundHalfUp($0.longitude * 1e6)), y: Int32(roundHalfUp($0.latitude * 1e6)),
                      z: Int32(roundHalfUp($0.elevation! * 10)))
        }
        XCTAssertEqual(v.vertices[0].flatMap { $0 }, expected)
    }

    func testGPXRoundTrip() throws {
        let (net, _) = try TrailNetwork.fromGPX(try GPXDocument(contentsOf: tetonGPX))
        let a = try TVRFile(data: try net.serialize())
        let gpxText = try a.gpx(level: 0)
        var o = GPXConversionOptions()
        o.simplifyMeters = 0
        o.write.levelTolerances = []
        let (net2, _) = try TrailNetwork.fromGPX(try GPXDocument(data: Data(gpxText.utf8)), options: o)
        let b = try TVRFile(data: try net2.serialize(options: o.write))
        var joined: [GridPoint] = []
        for ei in a.edges.indices {
            let vs = try a.vertices(edge: ei)
            joined += joined.isEmpty ? vs[...] : vs.dropFirst()
        }
        XCTAssertEqual(try b.vertices(edge: 0), joined)
        XCTAssertLessThanOrEqual(abs(Int64(a.routes[0].lengthMM) - Int64(b.routes[0].lengthMM)), 4)
    }

    func testLargeGPXParses() throws {
        // Over 10 MB of XML, as for a long trail. XMLParser on Linux rejected this when it
        // was handed the whole document at once.
        func fixed5(_ n: Int) -> String {
            let s = String(n % 100_000)
            return "\(n / 100_000)." + String(repeating: "0", count: 5 - s.count) + s
        }
        let count = 180_000
        var xml = #"<?xml version="1.0" encoding="UTF-8"?>"# + "\n"
            + #"<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1"><trk><name>Big</name><trkseg>"#
            + "\n"
        xml.reserveCapacity(count * 64 + 200)
        for i in 0 ..< count {
            xml += #"<trkpt lat=""# + fixed5(4_300_000 + i) + #"" lon="-110.80000"><ele>"#
                + "\(2000 + i % 500)</ele></trkpt>\n"
        }
        xml += "</trkseg></trk></gpx>\n"
        let data = Data(xml.utf8)
        XCTAssertGreaterThan(data.count, 10_500_000)
        let doc = try GPXDocument(data: data)
        XCTAssertEqual(doc.lines.count, 1)
        XCTAssertEqual(doc.lines[0].points.count, count)
        let last = try XCTUnwrap(doc.lines[0].points.last)
        XCTAssertEqual(last.latitude, 44.79999, accuracy: 1e-9)
        XCTAssertEqual(last.elevation, Double(2000 + (count - 1) % 500))
    }

    func testInvalidGPXRejected() {
        let missingLatitude = #"<gpx version="1.1"><trk><trkseg><trkpt lon="1"/></trkseg></trk></gpx>"#
        XCTAssertThrowsError(try GPXDocument(data: Data(missingLatitude.utf8))) {
            XCTAssertEqual($0 as? TVRError, TVRError("GPX point without valid lat/lon"))
        }
        let outOfRange = #"<gpx version="1.1"><trk><trkseg><trkpt lat="91" lon="1"/></trkseg></trk></gpx>"#
        XCTAssertThrowsError(try GPXDocument(data: Data(outOfRange.utf8))) {
            XCTAssertTrue("\($0)".contains("out of range"), "\($0)")
        }
        let badElevation = #"<gpx version="1.1"><trk><trkseg><trkpt lat="1" lon="1"><ele>nan</ele></trkpt></trkseg></trk></gpx>"#
        XCTAssertThrowsError(try GPXDocument(data: Data(badElevation.utf8)))
        let unfinished = #"<gpx version="1.1"><trk><trkseg>"#
        XCTAssertThrowsError(try GPXDocument(data: Data(unfinished.utf8))) {
            XCTAssertTrue("\($0)".hasPrefix("GPX is not valid XML"), "\($0)")
        }
    }

    func testPeerRoutesAndAlternates() throws {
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
        let main = net.addRoute(name: "Main", entries: [.init(edge: trunk, reversed: false), .init(edge: west, reversed: false)])
        net.addRoute(name: "East alternate", entries: [.init(edge: east, reversed: false)], alternateOf: main)
        net.addRoute(name: "North branch", entries: [.init(edge: trunk, reversed: false), .init(edge: branch, reversed: false)])
        net.addRoute(name: "Main southbound", entries: [.init(edge: west, reversed: true), .init(edge: trunk, reversed: true)])
        var options = TrailNetwork.WriteOptions()
        options.levelTolerances = [10, 40]
        let file = try TVRFile(data: try net.serialize(options: options))
        try file.validate()
        XCTAssertEqual(file.nodes.count, 4)
        XCTAssertEqual(file.routes[1].alternateOf, main)
        XCTAssertNil(file.routes[2].alternateOf)
        XCTAssertEqual(file.routes[0].lengthMM, file.routes[3].lengthMM)
        XCTAssertEqual(file.routes[3].ascentDM, file.routes[0].descentDM)
        XCTAssertEqual(file.routes[3].descentDM, file.routes[0].ascentDM)
        XCTAssertEqual(Set(file.routes(usingEdge: trunk)), [0, 2, 3])
    }

    /// The branching network of the Python tests: Trunk S-J, West and East J-E, Branch J-F.
    private func branchingNetwork() throws -> (TrailNetwork, trunk: Int, west: Int, east: Int, branch: Int) {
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
        return (net, trunk, west, east, branch)
    }

    func testRouteWithGap() throws {
        let (net, trunk, west, _, branch) = try branchingNetwork()
        // West ends at E, Branch starts at J: the route continues elsewhere.
        net.addRoute(name: "With gap", entries: [.init(edge: trunk), .init(edge: west), .init(edge: branch, gapBefore: true)])
        var options = TrailNetwork.WriteOptions()
        options.levelTolerances = [160]
        let file = try TVRFile(data: try net.serialize(options: options))
        try file.validate()
        XCTAssertEqual(file.entries(route: 0).map(\.gapBefore), [false, false, true])
        XCTAssertEqual(file.routes[0].lengthMM, file.edges[trunk].lengthMM + file.edges[west].lengthMM + file.edges[branch].lengthMM)
        let start = TrailPosition(edge: branch, distance: 0, offTrail: 0, longitude: -110.00, latitude: 43.01)
        XCTAssertEqual(file.routeDistances(route: 0, to: start),
                       [Double(file.edges[trunk].lengthMM + file.edges[west].lengthMM) / 1000])
        let gpx = try file.gpx(level: 0)
        XCTAssertEqual(gpx.components(separatedBy: "<trkseg>").count - 1, 3) // route in two pieces, East alone

        net.addRoute(name: "Starts with gap", entries: [.init(edge: trunk, gapBefore: true)])
        XCTAssertThrowsError(try net.serialize()) {
            XCTAssertEqual("\($0)", "route 1 \"Starts with gap\": the first edge cannot have a gap before it")
        }
    }

    func testRolesGroupsAndSections() throws {
        let (net, trunk, west, east, branch) = try branchingNetwork()
        let main = net.addRoute(name: "Main", entries: [.init(edge: trunk), .init(edge: west)], role: .main)
        let group = net.addRoute(name: "Alternates", entries: [], role: .group)
        net.addRoute(name: "East", entries: [.init(edge: east)], alternateOf: main, role: .detour, partOf: group)
        net.addRoute(name: "To the hut", entries: [.init(edge: branch)], alternateOf: main, role: .access, partOf: group)
        net.addRoute(name: "Section 1", entries: [.init(edge: trunk)], role: .section, partOf: main)
        var options = TrailNetwork.WriteOptions()
        options.levelTolerances = [160]
        let data = try net.serialize(options: options)
        let file = try TVRFile(data: data)
        try file.validate()
        XCTAssertEqual(file.routes.map(\.role), [.main, .group, .detour, .access, .section])
        XCTAssertEqual(file.routes.map(\.partOf), [nil, nil, group, group, main])
        XCTAssertEqual(file.parts(of: group), [2, 3])
        XCTAssertEqual(file.routes[group].entryCount, 0)
        XCTAssertEqual(file.routes[group].lengthMM, 0)
        XCTAssertTrue(file.entries(route: group).isEmpty)
        XCTAssertFalse(try file.gpx(level: 0).contains("<name>Alternates</name>"))
        XCTAssertEqual(RouteRole(flags: 9), .none) // unknown roles read as none
        XCTAssertEqual(RouteRole(name: "terminus"), .terminus)

        net.addRoute(name: "Bad group", entries: [.init(edge: trunk)], role: .group)
        XCTAssertThrowsError(try net.serialize()) {
            XCTAssertEqual("\($0)", "route 5 \"Bad group\" is a group and cannot have edges of its own")
        }
    }

    func testPartOfCycleRejected() throws {
        let (net, _, west, east, _) = try branchingNetwork()
        net.addRoute(name: "A", entries: [.init(edge: west)], role: .section, partOf: 1)
        net.addRoute(name: "B", entries: [.init(edge: east)], role: .section, partOf: 0)
        XCTAssertThrowsError(try net.serialize()) {
            XCTAssertEqual("\($0)", "route 0 \"A\": parts form a cycle (a route is part of itself)")
        }
    }

    func testLatitudeBeyondPoleRejected() throws {
        // addLine does not check its points; the writer must not produce a file readers reject.
        let net = try TrailNetwork(hasElevation: false)
        XCTAssertNotNil(net.addLine([(10, 89.99, nil), (10.01, 90.01, nil)], name: "North"))
        XCTAssertThrowsError(try net.serialize()) { error in
            XCTAssertTrue("\(error)".hasPrefix("edge 0 \"North\": latitude 90.0"), "\(error)")
            XCTAssertTrue("\(error)".contains("is beyond the pole"), "\(error)")
        }
    }

    func testDisconnectedRouteRejected() throws {
        let net = try TrailNetwork(hasElevation: false)
        let a = try XCTUnwrap(net.addLine([(-110, 43, nil), (-110, 43.01, nil)]))
        let b = try XCTUnwrap(net.addLine([(-109, 43, nil), (-109, 43.01, nil)]))
        net.addRoute(name: "Broken", entries: [.init(edge: a, reversed: false), .init(edge: b, reversed: false)])
        XCTAssertThrowsError(try net.serialize()) { error in
            XCTAssertEqual("\(error)", "route 0 \"Broken\": edge 1 does not start where the edge before it ends")
        }
        // The reader catches such a file too.
        let file = try TVRFile(data: try net.serialize(.init(), routesMustConnect: false))
        XCTAssertThrowsError(try file.validate()) { error in
            XCTAssertTrue("\(error)".contains("do not connect"), "\(error)")
        }
    }

    func testAntimeridian() throws {
        let net = try TrailNetwork(hasElevation: false)
        let east = (0 ..< 10).map { i -> TrailNetwork.Point in
            (longitude: 179.9990 + Double(i) * 0.0001, latitude: -16.5, elevation: nil)
        }
        let west = (0 ..< 10).map { i -> TrailNetwork.Point in
            (longitude: -179.9999 + Double(i) * 0.0001, latitude: -16.5, elevation: nil)
        }
        let pts = east + west
        let e = try XCTUnwrap(net.addLine(pts, name: "Across", simplifyMeters: 0))
        net.addRoute(name: "Across", entries: [.init(edge: e, reversed: false)])
        var options = TrailNetwork.WriteOptions()
        options.levelTolerances = []
        let file = try TVRFile(data: try net.serialize(options: options))
        let v = try file.validate()
        XCTAssertEqual(v.vertices[0][0].count, 20)
        XCTAssertEqual(Double(file.edges[0].lengthMM) / 1000, 213.4, accuracy: 1.0)
        XCTAssertEqual(file.chunks[0].geomLength, 2 * 19)
    }
}

final class EditingTests: XCTestCase {
    /// Rebuilds the Teton file the way an editor saves it: nodes, edges and
    /// routes with their ids, nothing simplified. The bytes come out the same.
    func testEditorStyleRebuildKeepsFileIdentical() throws {
        let original = try Data(contentsOf: tetonTVR)
        let file = try TVRFile(data: original)
        func point(_ g: GridPoint) -> TrailNetwork.Point {
            let (lon, lat) = file.degrees(g)
            return (lon, lat, file.elevation(g))
        }
        let net = try TrailNetwork(coordinatePrecision: file.coordinatePrecision,
                                   elevationPrecision: file.elevationPrecision, hasElevation: file.hasElevation)
        for (i, n) in file.nodes.enumerated() {
            XCTAssertEqual(try net.addNode(point(n.point), id: n.id, tags: file.tags(.node, index: i)), i)
        }
        for (i, e) in file.edges.enumerated() {
            let pts = try file.vertices(edge: i).map(point)
            XCTAssertEqual(try net.addEdge(pts, from: e.startNode, to: e.endNode, name: file.string(e.name),
                                           id: e.id, tags: file.tags(.edge, index: i)), i)
        }
        for (i, r) in file.routes.enumerated() {
            net.addRoute(name: file.string(r.name), entries: Array(file.entries(route: i)),
                         alternateOf: r.alternateOf, tags: file.tags(.route, index: i), id: r.id, role: r.role,
                         partOf: r.partOf)
        }
        for (k, v) in file.tags(.file) { net.setFileTag(k, v) }
        let rebuilt = try net.serialize()
        XCTAssertEqual(rebuilt.count, original.count)
        XCTAssertTrue(rebuilt == original, "rebuilt file differs from the original")
    }

    func testGivenIDsAndNodeTagsAreWritten() throws {
        let net = try TrailNetwork()
        let a = try net.addNode((-110.0, 43.0, 2000), id: 0xA, tags: [("name", "Trailhead")])
        let b = try net.addNode((-110.0, 43.05, 2300), id: 0xB)
        // 5.6 km without intermediate points: split into segments of at most 1 km.
        let e = try net.addEdge([(-110.000001, 43.0, 2000), (-110.0, 43.050001, 2300)], from: a, to: b,
                                name: "Climb", id: 0xE, tags: [("surface", "gravel")])
        let r = net.addRoute(name: "Up", entries: [.init(edge: e, reversed: false)], id: 0x1)
        net.addRoute(name: "Down", entries: [.init(edge: e, reversed: true)], alternateOf: r) // derived id
        let file = try TVRFile(data: try net.serialize())
        let v = try file.validate()
        XCTAssertEqual(file.nodes.map(\.id), [0xA, 0xB])
        XCTAssertEqual(file.edges[0].id, 0xE)
        XCTAssertEqual(file.routes[0].id, 0x1)
        XCTAssertNotEqual(file.routes[1].id, 0)
        XCTAssertEqual(file.tags(.node, index: 0).map { $0.value }, ["Trailhead"])
        XCTAssertEqual(file.tags(.edge, index: 0).map { $0.key }, ["surface"])
        XCTAssertEqual(v.vertices[0][0].first, file.nodes[0].point)
        XCTAssertEqual(v.vertices[0][0].last, file.nodes[1].point)
        XCTAssertEqual(v.vertices[0][0].count, 7) // 5.56 km in 6 pieces
        XCTAssertEqual(Double(file.edges[0].lengthMM) / 1000, 5554.7, accuracy: 1)
    }

    func testEditorErrorsAreReadable() throws {
        let net = try TrailNetwork()
        let a = try net.addNode((-110.0, 43.0, nil), id: 7)
        let b = try net.addNode((-110.0, 43.01, nil))
        XCTAssertThrowsError(try net.addNode((-110.000001, 43.000001, nil))) {
            XCTAssertEqual("\($0)", "node 2 falls on the same grid position as node 0; "
                + "merge the two nodes or use a finer coordinate precision")
        }
        XCTAssertThrowsError(try net.addEdge([(-110.0, 43.0, nil), (-110.000001, 43.0, nil)], from: a, to: a, name: "Tiny")) {
            XCTAssertEqual("\($0)", "edge 0 \"Tiny\": all its points fall on one grid position; "
                + "delete the edge or use a finer coordinate precision")
        }
        XCTAssertThrowsError(try net.addEdge([(-110.0, 43.0, nil), (-110.0, 43.01, nil)], from: a, to: 9)) {
            XCTAssertEqual("\($0)", "edge 0: node 9 does not exist")
        }
        XCTAssertThrowsError(try net.addEdge([(-110.0, 43.0, nil), (-110.0, 95, nil)], from: a, to: b)) {
            XCTAssertTrue("\($0)".contains("not a valid longitude and latitude"), "\($0)")
        }
        XCTAssertThrowsError(try TrailNetwork(coordinatePrecision: 9)) {
            XCTAssertTrue("\($0)".hasPrefix("coordinate precision must be"), "\($0)")
        }
        XCTAssertTrue(net.edges.isEmpty, "failed calls must not add anything")

        // Problems found when writing: each case on a fresh network with
        // two edges, 0 (south to middle) and 1 (middle to east).
        func expect(_ message: String, options: TrailNetwork.WriteOptions = .init(),
                    file: StaticString = #filePath, line: UInt = #line,
                    _ build: (TrailNetwork) throws -> Void) throws
        {
            let net = try TrailNetwork(hasElevation: false)
            let s = try net.addNode((-110.0, 43.0, nil))
            let m = try net.addNode((-110.0, 43.01, nil))
            let e = try net.addNode((-109.99, 43.01, nil))
            try net.addEdge([(-110.0, 43.0, nil), (-110.0, 43.01, nil)], from: s, to: m, id: 5)
            try net.addEdge([(-110.0, 43.01, nil), (-109.99, 43.01, nil)], from: m, to: e, id: 6)
            try build(net)
            XCTAssertThrowsError(try net.serialize(options: options), file: file, line: line) {
                XCTAssertEqual("\($0)", message, file: file, line: line)
            }
        }
        let both: [RouteEntry] = [.init(edge: 0, reversed: false), .init(edge: 1, reversed: false)]
        try expect("edges 0 and 2 have the same id 5") { net in
            _ = try net.addEdge([(-110.0, 43.0, nil), (-109.99, 43.01, nil)], from: 0, to: 2, id: 5)
        }
        try expect("route 0: the id must not be 0") { net in
            _ = net.addRoute(name: "", entries: both, id: 0)
        }
        try expect("route 0 \"Wrong way\": edge 1 does not start where the edge before it ends") { net in
            _ = net.addRoute(name: "Wrong way", entries: [.init(edge: 0, reversed: false), .init(edge: 1, reversed: true)])
        }
        try expect("route 0 \"A\": alternates form a cycle (a route is an alternate of itself)") { net in
            net.addRoute(name: "A", entries: both, alternateOf: 1)
            net.addRoute(name: "B", entries: both, alternateOf: 0)
        }
        try expect("route 0 \"A\": alternate of route 5, which does not exist") { net in
            _ = net.addRoute(name: "A", entries: both, alternateOf: 5)
        }
        try expect("edge 2: tag \"surface\" appears twice") { net in
            try net.addEdge([(-110.0, 43.0, nil), (-109.99, 43.01, nil)], from: 0, to: 2,
                            tags: [("surface", "rock"), ("surface", "gravel")])
            net.addRoute(name: "", entries: both)
        }
        var options = TrailNetwork.WriteOptions()
        options.levelTolerances = [40, 10]
        try expect("level tolerances must be positive and increasing, not [40.0, 10.0]", options: options) { _ in }
    }
}
