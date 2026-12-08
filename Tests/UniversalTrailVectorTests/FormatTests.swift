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
        XCTAssertEqual(v.vertices.map { $0.reduce(0) { $0 + $1.count } }, [2113, 598, 194, 63, 18, 8])
        XCTAssertEqual(v.vertices[0][2][100], GridPoint(x: -11_085_107, y: 4_372_558, z: 3195))
        XCTAssertEqual(v.cumulativeMeters[2][100], 2233.2419036090305, accuracy: 1e-6)
        XCTAssertEqual(file.fileTag("attribution"), "OpenStreetMap contributors")
        XCTAssertEqual(file.string(file.routes[0].name), "Teton Crest Trail — day plan")
        XCTAssertTrue(file.warnings.isEmpty, "\(file.warnings)")
    }

    func testLevelChoice() throws {
        let file = try TVRFile(contentsOf: tetonTVR)
        XCTAssertEqual(file.level(forTolerance: 0.5), 0)
        XCTAssertEqual(file.level(forTolerance: 10), 1)
        XCTAssertEqual(file.level(forTolerance: 100), 2)
        XCTAssertEqual(file.level(forTolerance: 100_000), file.levels.count - 1)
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
        let (net, warnings) = TrailNetwork.fromGPX(try GPXDocument(contentsOf: tetonGPX), options: o)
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
        let (net, _) = TrailNetwork.fromGPX(gpx, options: o)
        let file = try TVRFile(data: try net.serialize(options: o.write))
        let v = try file.validate()
        let expected = gpx.lines.flatMap(\.points).map {
            GridPoint(x: Int32(roundHalfUp($0.longitude * 1e6)), y: Int32(roundHalfUp($0.latitude * 1e6)),
                      z: Int32(roundHalfUp($0.elevation! * 10)))
        }
        XCTAssertEqual(v.vertices[0].flatMap { $0 }, expected)
    }

    func testGPXRoundTrip() throws {
        let (net, _) = TrailNetwork.fromGPX(try GPXDocument(contentsOf: tetonGPX))
        let a = try TVRFile(data: try net.serialize())
        let gpxText = try a.gpx(level: 0)
        var o = GPXConversionOptions()
        o.simplifyMeters = 0
        o.write.levelTolerances = []
        let (net2, _) = TrailNetwork.fromGPX(try GPXDocument(data: Data(gpxText.utf8)), options: o)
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
        let net = TrailNetwork()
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

    func testDisconnectedRouteRejected() throws {
        let net = TrailNetwork(hasElevation: false)
        let a = try XCTUnwrap(net.addLine([(-110, 43, nil), (-110, 43.01, nil)]))
        let b = try XCTUnwrap(net.addLine([(-109, 43, nil), (-109, 43.01, nil)]))
        net.addRoute(name: "Broken", entries: [.init(edge: a, reversed: false), .init(edge: b, reversed: false)])
        let file = try TVRFile(data: try net.serialize())
        XCTAssertThrowsError(try file.validate()) { error in
            XCTAssertTrue("\(error)".contains("do not connect"), "\(error)")
        }
    }

    func testAntimeridian() throws {
        let net = TrailNetwork(hasElevation: false)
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
