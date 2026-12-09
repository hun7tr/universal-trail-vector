import Foundation
import XCTest
@testable import UniversalTrailVector

/// Joining GPX tracks that touch (GPXConversionOptions.snapMeters).
final class JunctionTests: XCTestCase {
    typealias LonLat = (lon: Double, lat: Double)

    /// About 81 m per 0.001 degrees of longitude and 111 m per 0.001 degrees of latitude here.
    static let lon0 = -110.0, lat0 = 43.0
    static let metersPerDegreeLon = 81_400.0

    /// Evenly spaced points from a to b, both included.
    func line(_ a: LonLat, _ b: LonLat, points n: Int) -> [LonLat] {
        (0 ..< n).map { i in
            let t = Double(i) / Double(n - 1)
            return (a.lon + (b.lon - a.lon) * t, a.lat + (b.lat - a.lat) * t)
        }
    }

    func east(_ meters: Double) -> Double { meters / Self.metersPerDegreeLon }

    func gpx(_ tracks: [(String, [LonLat])]) throws -> GPXDocument {
        var xml = "<gpx version=\"1.1\" xmlns=\"http://www.topografix.com/GPX/1/1\">"
        for (name, points) in tracks {
            xml += "<trk><name>\(name)</name><trkseg>"
            for p in points {
                xml += "<trkpt lat=\"\(String(format: "%.8f", p.lat))\" lon=\"\(String(format: "%.8f", p.lon))\">"
                    + "<ele>2000</ele></trkpt>"
            }
            xml += "</trkseg></trk>"
        }
        return try GPXDocument(data: Data((xml + "</gpx>").utf8))
    }

    func convert(_ doc: GPXDocument, snap: Double, simplify: Double = 0) throws -> (TVRFile, [String]) {
        var o = GPXConversionOptions()
        o.snapMeters = snap
        o.simplifyMeters = simplify
        o.write.simplifyMeters = simplify
        o.write.levelTolerances = [10, 40]
        let (net, warnings) = try TrailNetwork.fromGPX(doc, options: o)
        let file = try TVRFile(data: try net.serialize(options: o.write))
        try file.validate()
        return (file, warnings)
    }

    func degrees(_ file: TVRFile) -> [Int] {
        var d = [Int](repeating: 0, count: file.nodes.count)
        for e in file.edges {
            d[e.startNode] += 1
            d[e.endNode] += 1
        }
        return d
    }

    func routeNames(_ file: TVRFile) -> [String] { file.routes.map { file.string($0.name) } }

    func routeEdgeNames(_ file: TVRFile, _ route: Int) -> [String] {
        let r = file.routes[route]
        return file.routeEntries[r.firstEntry ..< r.firstEntry + r.entryCount].map { file.string(file.edges[$0.edge].name) }
    }

    /// Main trail 2.2 km north, every 55 m a point.
    var main: [LonLat] { line((Self.lon0, 43.000), (Self.lon0, 43.020), points: 41) }

    func testSideTrailStartingNextToTheMainTrailGetsAJunction() throws {
        // Starts 5 m east of the main trail, between two of its points, and leads 800 m east.
        let side = line((Self.lon0 + east(5), 43.0103), (Self.lon0 + 0.01, 43.0103), points: 10)
        let doc = try gpx([("Main", main), ("Side", side)])

        let (file, warnings) = try convert(doc, snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 3)
        XCTAssertEqual(file.nodes.count, 4)
        XCTAssertEqual(degrees(file).filter { $0 == 3 }.count, 1)
        let junction = try XCTUnwrap(file.nodes.indices.first { degrees(file)[$0] == 3 })
        XCTAssertEqual(file.nodes[junction].point.x, -11_000_000)
        XCTAssertEqual(file.nodes[junction].point.y, 4_301_030)
        XCTAssertEqual(routeNames(file), ["Main", "Side"])
        XCTAssertEqual(routeEdgeNames(file, 0), ["Main", "Main"])
        // The cut adds a point on the line, it does not change the main trail.
        XCTAssertEqual(file.summary(level: 0).vertices, 41 + 2 + 10)
        let (plain, _) = try convert(try gpx([("Main", main)]), snap: 0)
        XCTAssertEqual(Double(file.routes[0].lengthMM), Double(plain.routes[0].lengthMM), accuracy: 2)

        // Without joining, or with a smaller distance, the side trail stays apart.
        for snap in [0.0, 3.0] {
            let (apart, _) = try convert(doc, snap: snap)
            XCTAssertEqual(apart.edges.count, 2, "snap \(snap)")
            XCTAssertEqual(degrees(apart).max(), 1, "snap \(snap)")
        }
    }

    func testEndNextToAPointUsesThatPoint() throws {
        // 4 m east of the main trail's 21st point (43.010).
        let side = line((Self.lon0 + east(4), 43.0100), (Self.lon0 + 0.01, 43.0100), points: 10)
        let (file, _) = try convert(try gpx([("Main", main), ("Side", side)]), snap: 10)
        XCTAssertEqual(file.edges.count, 3)
        XCTAssertEqual(file.summary(level: 0).vertices, 41 + 1 + 10, "no point is added")
    }

    func testAlternateJoinsAtBothEndsAndNearbyEndsShareAJunction() throws {
        // An alternate that leaves the main trail 3 m to the west and returns 2 m to the west,
        // and a spur that starts 1 m further north than the alternate, on the other side.
        var alternate = line((Self.lon0 - east(3), 43.0051), (Self.lon0 - 0.004, 43.0080), points: 8)
        alternate += line((Self.lon0 - 0.004, 43.0090), (Self.lon0 - east(2), 43.0151), points: 8)
        let spur = line((Self.lon0 + east(4), 43.00511), (Self.lon0 + 0.005, 43.0040), points: 6)
        let (file, warnings) = try convert(try gpx([("Main", main), ("Alternate", alternate), ("Spur", spur)]), snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 5) // main in 3 pieces, alternate, spur
        XCTAssertEqual(degrees(file).sorted(), [1, 1, 1, 3, 4])
        XCTAssertEqual(routeNames(file), ["Main", "Alternate", "Spur"])
        XCTAssertEqual(routeEdgeNames(file, 0), ["Main", "Main", "Main"])
        // The alternate starts and ends on the main route.
        let mainNodes = Set(file.routeEntries[0 ..< 3].flatMap { [file.edges[$0.edge].startNode, file.edges[$0.edge].endNode] })
        let alt = file.edges[file.routeEntries[file.routes[1].firstEntry].edge]
        XCTAssertTrue(mainNodes.contains(alt.startNode))
        XCTAssertTrue(mainNodes.contains(alt.endNode))
    }

    func testDayStagesThatAlmostMeetAreChained() throws {
        let day1 = line((Self.lon0, 43.000), (Self.lon0, 43.010), points: 11)
        let day2 = line((Self.lon0 + east(4), 43.010), (Self.lon0, 43.020), points: 11)
        let doc = try gpx([("Day 1", day1), ("Day 2", day2)])
        let (joined, _) = try convert(doc, snap: 10)
        XCTAssertEqual(joined.nodes.count, 3)
        XCTAssertEqual(joined.routes.count, 1)
        XCTAssertEqual(routeEdgeNames(joined, 0), ["Day 1", "Day 2"])
        let (apart, _) = try convert(doc, snap: 0)
        XCTAssertEqual(apart.nodes.count, 4)
        XCTAssertEqual(apart.routes.count, 2)
    }

    func testTrackEndingOnItselfMakesALoop() throws {
        // A lollipop: 1.1 km north, a loop to the east and back to 5 m beside the way up.
        var track = line((Self.lon0, 43.000), (Self.lon0, 43.010), points: 21)
        track += [(Self.lon0 + 0.004, 43.010), (Self.lon0 + 0.004, 43.005), (Self.lon0 + east(5), 43.005)]
        let (file, warnings) = try convert(try gpx([("Lollipop", track)]), snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 2)
        XCTAssertEqual(file.nodes.count, 2)
        let loop = try XCTUnwrap(file.edges.first { $0.startNode == $0.endNode })
        XCTAssertEqual(degrees(file)[loop.startNode], 3)
        XCTAssertEqual(file.nodes[loop.startNode].point.y, 4_300_500)
        XCTAssertEqual(file.routes.count, 1)
    }

    func testFarTracksAndCrossingsStayApart() throws {
        // Ends 50 m away, and a track that crosses the main trail without ending on it.
        let far = line((Self.lon0 + east(50), 43.0103), (Self.lon0 + 0.01, 43.0103), points: 5)
        let crossing = line((Self.lon0 - 0.003, 43.0150), (Self.lon0 + 0.003, 43.0160), points: 7)
        let (file, _) = try convert(try gpx([("Main", main), ("Far", far), ("Crossing", crossing)]), snap: 10)
        XCTAssertEqual(file.edges.count, 3)
        XCTAssertEqual(degrees(file).max(), 1)
    }

    func testShortConnectorDoesNotCollapse() throws {
        // A 7 m connector between the ends of two tracks, as in OpenStreetMap exports.
        let a = line((Self.lon0, 43.000), (Self.lon0, 43.005), points: 6)
        let b = line((Self.lon0 + east(6), 43.00504), (Self.lon0 + 0.005, 43.008), points: 6)
        let connector: [LonLat] = [(Self.lon0, 43.005), (Self.lon0 + east(3), 43.00502), (Self.lon0 + east(6), 43.00504)]
        let (file, warnings) = try convert(try gpx([("A", a), ("Connector", connector), ("B", b)]), snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 3)
        XCTAssertEqual(file.nodes.count, 4)
        XCTAssertEqual(file.routes.count, 1, "A, connector and B chain into one route")
    }

    func testSnappingLeavesTheTestTrackUnchanged() throws {
        // The day stages of the Teton track meet exactly; joining must not change the file.
        let doc = try GPXDocument(contentsOf: tetonGPX)
        var o = GPXConversionOptions()
        o.generator = prototypeGenerator
        o.snapMeters = 10
        let (net, _) = try TrailNetwork.fromGPX(doc, options: o)
        XCTAssertEqual(try net.serialize(options: o.write), try Data(contentsOf: tetonTVR))
    }

    func testSnapDistanceIsChecked() throws {
        var o = GPXConversionOptions()
        o.snapMeters = 5000
        XCTAssertThrowsError(try TrailNetwork.fromGPX(try gpx([("Main", main)]), options: o))
    }
}
