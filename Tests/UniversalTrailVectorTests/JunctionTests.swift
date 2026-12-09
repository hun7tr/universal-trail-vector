import Foundation
import XCTest
@testable import UniversalTrailVector

/// Joining GPX tracks that touch, cross or run along each other (GPXConversionOptions.snapMeters).
final class JunctionTests: XCTestCase {
    typealias LonLat = (lon: Double, lat: Double)

    /// About 81 m per 0.001 degrees of longitude and 111 m per 0.001 degrees of latitude here.
    static let lon0 = -110.0, lat0 = 43.0
    static let metersPerDegreeLon = 81_400.0
    static let metersPerDegreeLat = 111_050.0

    /// Evenly spaced points from a to b, both included.
    func line(_ a: LonLat, _ b: LonLat, points n: Int) -> [LonLat] {
        (0 ..< n).map { i in
            let t = Double(i) / Double(n - 1)
            return (a.lon + (b.lon - a.lon) * t, a.lat + (b.lat - a.lat) * t)
        }
    }

    func east(_ meters: Double) -> Double { meters / Self.metersPerDegreeLon }

    /// A track through corners given in meters east and north of (lon0, lat0), a point every
    /// `step` meters, each moved by up to `noise` meters east and north (the same every run).
    func path(_ corners: [(Double, Double)], step: Double = 20, noise: Double = 0, seed: UInt64 = 1) -> [LonLat] {
        var state = seed
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(UInt64(1) << 53) * 2 - 1
        }
        var points: [(Double, Double)] = []
        for (a, b) in zip(corners, corners.dropFirst()) {
            let n = max(1, Int(((b.0 - a.0) * (b.0 - a.0) + (b.1 - a.1) * (b.1 - a.1)).squareRoot() / step))
            for i in 0 ..< n {
                let t = Double(i) / Double(n)
                points.append((a.0 + t * (b.0 - a.0), a.1 + t * (b.1 - a.1)))
            }
        }
        points.append(corners[corners.count - 1])
        return points.map { p in
            let x = p.0 + noise * random(), y = p.1 + noise * random()
            return (Self.lon0 + x / Self.metersPerDegreeLon, Self.lat0 + y / Self.metersPerDegreeLat)
        }
    }

    /// Where a node is, in meters east and north of (lon0, lat0).
    func position(_ file: TVRFile, _ node: Int) -> (x: Double, y: Double) {
        let p = file.nodes[node].point
        return ((Double(p.x) / 1e5 - Self.lon0) * Self.metersPerDegreeLon, (Double(p.y) / 1e5 - Self.lat0) * Self.metersPerDegreeLat)
    }

    /// Nodes with three edges or more, south to north.
    func junctions(_ file: TVRFile) -> [(x: Double, y: Double, degree: Int)] {
        let d = degrees(file)
        return file.nodes.indices.filter { d[$0] >= 3 }.map { (position(file, $0).x, position(file, $0).y, d[$0]) }
            .sorted { ($0.y, $0.x) < ($1.y, $1.x) }
    }

    func entries(_ file: TVRFile, _ route: Int) -> ArraySlice<RouteEntry> {
        let r = file.routes[route]
        return file.routeEntries[r.firstEntry ..< r.firstEntry + r.entryCount]
    }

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

    func convert(_ doc: GPXDocument, snap: Double, simplify: Double = 0,
                 configure: (inout GPXConversionOptions) -> Void = { _ in }) throws -> (TVRFile, [String])
    {
        var o = GPXConversionOptions()
        configure(&o)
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

    func testFarTracksStayApart() throws {
        // Ends 50 m away, and a track that passes 30 m east of the main trail's end.
        let far = line((Self.lon0 + east(50), 43.0103), (Self.lon0 + 0.01, 43.0103), points: 5)
        let past = line((Self.lon0 + east(30), 43.0190), (Self.lon0 + east(30), 43.0250), points: 7)
        let (file, _) = try convert(try gpx([("Main", main), ("Far", far), ("Past", past)]), snap: 10)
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

    // MARK: Crossings, shared stretches and spurs

    func testCrossingTracksGetAJunction() throws {
        let main = path([(0, 0), (0, 3000)])
        let crossing = path([(-500, 1000), (500, 1400)])
        let doc = try gpx([("Main", main), ("Crossing", crossing)])
        let (file, warnings) = try convert(doc, snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 4)
        let j = junctions(file)
        XCTAssertEqual(j.count, 1)
        XCTAssertEqual(j.first?.degree, 4)
        XCTAssertEqual(j.first?.x ?? 99, 0, accuracy: 2)
        XCTAssertEqual(j.first?.y ?? 0, 1200, accuracy: 2)
        XCTAssertEqual(routeNames(file), ["Main", "Crossing"])
        XCTAssertEqual(routeEdgeNames(file, 0), ["Main", "Main"])
        XCTAssertEqual(routeEdgeNames(file, 1), ["Crossing", "Crossing"])

        let (apart, _) = try convert(doc, snap: 10) { $0.findsCrossings = false }
        XCTAssertEqual(apart.edges.count, 2)
        XCTAssertEqual(degrees(apart).max(), 1)
    }

    func testFigureEightGetsAJunctionWhereItCrossesItself() throws {
        let eight = path([(0, 0), (0, 1000), (500, 1000), (500, 500), (-500, 500), (-500, 1200)])
        let (file, warnings) = try convert(try gpx([("Eight", eight)]), snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 3)
        let j = junctions(file)
        XCTAssertEqual(j.count, 1)
        XCTAssertEqual(j.first?.degree, 4)
        XCTAssertEqual(j.first?.y ?? 0, 500, accuracy: 2)
        XCTAssertEqual(file.routes.count, 1)
        XCTAssertEqual(file.routes[0].entryCount, 3)
    }

    func testAlternateThatFollowsTheMainTrailUsesItsEdges() throws {
        let main = path([(0, 0), (0, 3000)])
        // Comes in 3 m east of the main trail at 500 m, follows it to 1500 m,
        // goes round to the east and comes back to it at 2500 m.
        let alternate = path([(3, 500), (3, 1500), (400, 1800), (400, 2300), (2, 2500)])
        let doc = try gpx([("Main", main), ("Alternate", alternate)])
        let (file, warnings) = try convert(doc, snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 5, "the main trail in four pieces and the alternate's own part")
        let j = junctions(file)
        XCTAssertEqual(j.count, 2)
        XCTAssertEqual(j.map { $0.degree }, [3, 3])
        XCTAssertEqual(j.first?.y ?? 0, 1500, accuracy: 3)
        XCTAssertEqual(j.last?.y ?? 0, 2500, accuracy: 3)
        XCTAssertEqual(routeNames(file), ["Main", "Alternate"])
        XCTAssertEqual(routeEdgeNames(file, 0), ["Main", "Main", "Main", "Main"])
        XCTAssertEqual(routeEdgeNames(file, 1), ["Main", "Alternate"], "the shared kilometer is stored once")
        let start = position(file, file.edges[entries(file, 1).first!.edge].startNode)
        XCTAssertEqual(start.x, 0, accuracy: 3)
        XCTAssertEqual(start.y, 500, accuracy: 3)

        // Without shared stretches, the alternate keeps its own copy and only its ends join.
        let (copy, _) = try convert(doc, snap: 10) { $0.findsSharedStretches = false }
        XCTAssertEqual(copy.edges.count, 4)
        XCTAssertEqual(routeEdgeNames(copy, 1), ["Alternate"])
    }

    func testTrackFollowingAnotherBackwardsUsesItsEdgesReversed() throws {
        let main = path([(0, 0), (0, 3000)])
        let back = path([(800, 2200), (2, 1600), (2, 1000), (-600, 800)])
        let (file, warnings) = try convert(try gpx([("Main", main), ("Back", back)]), snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 5)
        XCTAssertEqual(junctions(file).map { $0.degree }, [3, 3])
        XCTAssertEqual(routeEdgeNames(file, 1), ["Back", "Main", "Back"])
        XCTAssertEqual(entries(file, 1).map { $0.reversed }, [false, true, false])
    }

    func testTwoNoisyRecordingsOfOneTrailBecomeOneEdge() throws {
        let monday = path([(0, 0), (0, 2000)], noise: 4, seed: 1)
        let tuesday = path([(0, 0), (0, 2000)], noise: 4, seed: 2)
        let (file, warnings) = try convert(try gpx([("Monday", monday), ("Tuesday", tuesday)]), snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 1)
        XCTAssertEqual(junctions(file).count, 0, "no junctions where the recordings cross each other")
        XCTAssertEqual(routeNames(file), ["Monday", "Tuesday"])
        XCTAssertEqual(routeEdgeNames(file, 1), ["Monday"])
    }

    func testOutAndBackBecomesASpur() throws {
        // North 1 km, 400 m east to a viewpoint and back 3 m beside the way there, then on north.
        let track = path([(0, 0), (0, 1000), (400, 1000), (400, 1003), (3, 1003), (3, 2000)])
        let (file, warnings) = try convert(try gpx([("Trail", track)]), snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 3)
        let j = junctions(file)
        XCTAssertEqual(j.map { $0.degree }, [3])
        XCTAssertEqual(j.first?.y ?? 0, 1000, accuracy: 4)
        let tip = file.nodes.indices.filter { degrees(file)[$0] == 1 }.map { position(file, $0) }.filter { $0.x > 300 }
        XCTAssertEqual(tip.count, 1, "the viewpoint is the end of a spur")
        XCTAssertEqual(file.routes.count, 1)
        let e = Array(entries(file, 0))
        XCTAssertEqual(e.count, 4)
        XCTAssertEqual(e[1].edge, e[2].edge, "out to the viewpoint and back on one edge")
        XCTAssertEqual(e.map { $0.reversed }, [false, false, true, false])
    }

    func testLollipopUsesTheStickTwice() throws {
        let track = path([(0, 0), (0, 800), (400, 1200), (0, 1600), (-400, 1200), (-2, 800), (-2, 0)])
        let (file, warnings) = try convert(try gpx([("Lollipop", track)]), snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 2)
        XCTAssertEqual(junctions(file).map { $0.degree }, [3])
        let e = Array(entries(file, 0))
        XCTAssertEqual(e.count, 3)
        XCTAssertEqual(e[0].edge, e[2].edge)
        XCTAssertEqual(e.map { $0.reversed }, [false, false, true])
        XCTAssertEqual(file.edges[e[1].edge].startNode, file.edges[e[1].edge].endNode, "the loop")
    }

    func testSwitchbacksStayOneLine() throws {
        // Legs of 150 m that are 12 m apart at the turns and spread out from there.
        var corners: [(Double, Double)] = []
        for i in 0 ..< 8 {
            let y = 60 * Double(i)
            corners += i % 2 == 0 ? [(0, y + 2), (150, y + 50)] : [(150, y + 2), (0, y + 50)]
        }
        let (file, warnings) = try convert(try gpx([("Switchbacks", path(corners, step: 10))]), snap: 10)
        XCTAssertEqual(warnings, [])
        XCTAssertEqual(file.edges.count, 1)
        XCTAssertEqual(file.nodes.count, 2)
    }
}
