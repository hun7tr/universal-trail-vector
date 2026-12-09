import Foundation
import XCTest
@testable import UniversalTrailVector

let tetonMapTVR = testData.appendingPathComponent("teton-crest-trail-map.tvr")
let mapSample = testData.appendingPathComponent("map-sample")

/// Whether this platform's zlib writes the same streams as the one that wrote
/// the test files (Linux zlib 1.3). If not, files are compared tile by tile.
func zlibReproduces(_ f: TVRFile) throws -> Bool {
    guard let map = f.map else { return true }
    for (i, t) in map.tiles.enumerated() where t.compression == MapFormat.compressionZlib {
        let start = map.dataRange.lowerBound + t.dataOffset
        return Zlib.compress(try f.mapTilePayload(i)) == Array(f.data[start ..< start + t.dataLength])
    }
    return true
}

/// Same bytes; or, where zlib differs from the one that wrote `expected`, the
/// same sections, tile records and uncompressed payloads.
func assertSameFile(_ actual: Data, _ expected: Data, file: StaticString = #filePath, line: UInt = #line) throws {
    let b = try TVRFile(data: expected)
    if try zlibReproduces(b) {
        XCTAssertEqual(actual.count, expected.count, file: file, line: line)
        XCTAssert(actual == expected, "files differ", file: file, line: line)
        return
    }
    let a = try TVRFile(data: actual)
    func bytes(_ f: TVRFile, _ type: String) -> Data? {
        f.sections.first { $0.type == type }.map { f.data[$0.offset ..< $0.offset + $0.length] }
    }
    XCTAssertEqual(a.sections.map(\.type), b.sections.map(\.type), file: file, line: line)
    for s in b.sections where s.type != "MTIL" && s.type != "MDAT" {
        XCTAssertEqual(bytes(a, s.type), bytes(b, s.type), s.type, file: file, line: line)
    }
    let ta = a.map?.tiles ?? [], tb = b.map?.tiles ?? []
    XCTAssertEqual(ta.count, tb.count, file: file, line: line)
    for i in 0 ..< min(ta.count, tb.count) {
        var x = ta[i], y = tb[i]
        (x.dataOffset, x.dataLength, x.compression) = (0, 0, 0)
        (y.dataOffset, y.dataLength, y.compression) = (0, 0, 0)
        XCTAssertEqual(x, y, "tile \(i)", file: file, line: line)
        XCTAssertEqual(try a.mapTilePayload(i), try b.mapTilePayload(i), "tile \(i)", file: file, line: line)
    }
}

/// Recomputes the section and header checksums after a test changed bytes.
func resealed(_ bytes: [UInt8]) -> Data {
    var b = bytes
    func u32(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24 }
    func put(_ v: UInt32, _ o: Int) {
        for k in 0 ..< 4 { b[o + k] = UInt8(v >> UInt32(8 * k) & 0xFF) }
    }
    let n = u32(24), table = u32(32)
    for i in 0 ..< n {
        let e = table + 32 * i
        let offset = u32(e + 8), length = u32(e + 16)
        put(CRC32.checksum(Array(b[offset ..< offset + length])), e + 24)
    }
    put(CRC32.checksum(Array(b[table ..< table + 32 * n]), continuing: CRC32.checksum(Array(b[0 ..< 60]))), 60)
    return Data(b)
}

final class MapTests: XCTestCase {
    func testZlib() throws {
        let raw = (0 ..< 5000).map { UInt8(($0 * 7 + $0 / 13) % 256) }
        let z = Zlib.compress(raw)
        XCTAssertLessThan(z.count, raw.count)
        XCTAssertEqual(try z.withUnsafeBytes { try Zlib.decompress($0, rawLength: raw.count) }, raw)
        XCTAssertThrowsError(try z.withUnsafeBytes { try Zlib.decompress($0, rawLength: raw.count - 1) })
        XCTAssertThrowsError(try z.withUnsafeBytes { try Zlib.decompress($0, rawLength: raw.count + 1) })
        XCTAssertThrowsError(try (z + [0]).withUnsafeBytes { try Zlib.decompress($0, rawLength: raw.count) })
        XCTAssertThrowsError(try z.dropLast().withUnsafeBytes { try Zlib.decompress($0, rawLength: raw.count) })
    }

    func testClassCodesAndTileBoxes() {
        XCTAssertEqual(MapFormat.knownCode(113), 113)
        XCTAssertEqual(MapFormat.knownCode(117), 110) // unknown forest type: coniferous forest
        XCTAssertEqual(MapFormat.knownCode(147), 140)
        XCTAssertEqual(MapFormat.knownCode(399), 350)
        XCTAssertNil(MapFormat.knownCode(99))
        // With 256 cells per degree, tile (0, 0) is the degree at 180° W, 90° N.
        XCTAssertEqual(MapFormat.tileBox(column: 0, row: 0, cellsPerDegree: 256, gridUnits: 100_000),
                       BBox(minX: -18_000_000, minY: 8_900_000, maxX: -17_900_000, maxY: 9_000_000))
        // 1/3 arc-second cells: tile edges fall between grid units and are rounded outward.
        let b = MapFormat.tileBox(column: 2015, row: 1381, cellsPerDegree: 10_800, gridUnits: 100_000)
        XCTAssertEqual(b.minX, Int32(floorDiv(100_000 * (256 * 2015 - 180 * 10_800), 10_800)))
        XCTAssertEqual(b.maxY, Int32(ceilDiv(100_000 * (90 * 10_800 - 256 * 1381), 10_800)))
        XCTAssertEqual(floorDiv(-7, 2), -4)
        XCTAssertEqual(ceilDiv(-7, 2), -3)
        XCTAssertEqual(floorMod(-7, 360), 353)
    }

    /// A map with one small raster of each kind and a few features.
    func sampleMap() throws -> MapData {
        var m = MapData()
        let dem = m.addSource(.init(name: "DEM", license: "Public domain", attribution: "Test DEM", date: "2026"))
        // 10 x 6 cells at 43.7°N, 110.8°W on a 3600 grid; the corner cell has no data.
        let col = (180 - 110.8) * 3600, row = (90 - 43.7) * 3600
        var values: [Int32] = [], has: [Bool] = []
        for j in 0 ..< 6 {
            for i in 0 ..< 10 {
                values.append(Int32(2000 + 3 * i - 5 * j - (i * j) % 4))
                has.append(!(i == 0 && j == 0))
            }
        }
        try m.addRaster(name: "Elevation", kind: .elevation, grid: 3600,
                        raster: .init(column: Int(col.rounded()), row: Int(row.rounded()), columns: 10, rows: 6,
                                      values: values, hasData: has),
                        source: dem, valueUnitMM: 1000, levels: 2)
        let classes: [MapData.Class] = [.init(code: 113, name: "lodgepole"), .init(code: 121, name: "aspen")]
        // 4 x 4 cells: 8 of class 1 and 8 of class 0 (a tie: the smaller index wins).
        let cv: [Int32] = [1, 1, 0, 0, 1, 1, 0, 0, 0, 0, 1, 1, 0, 0, 1, 1]
        try m.addRaster(name: "Land cover", kind: .classes, grid: 3600,
                        raster: .init(column: 248_880, row: 166_680, columns: 4, rows: 4, values: cv,
                                      hasData: [Bool](repeating: true, count: 16)),
                        classes: classes, levels: 2)
        var wiggle: [(longitude: Double, latitude: Double)] = []
        for k in 0 ..< 50 {
            let lon: Double = -110.8 + Double(k) * 0.0004
            let lat: Double = 43.7 + (k % 2 == 0 ? 0.0 : 0.00005)
            wiggle.append((longitude: lon, latitude: lat))
        }
        try m.addVectors(name: "Paths", kind: .lines, grid: 2700, classes: [.init(code: 201, name: "trail")],
                         features: [.init(classIndex: 0, name: "Death Canyon Trail", parts: [wiggle])],
                         tolerances: [0, 10])
        let ring = [(longitude: -110.80, latitude: 43.70), (longitude: -110.79, latitude: 43.70),
                    (longitude: -110.79, latitude: 43.71), (longitude: -110.80, latitude: 43.70)]
        try m.addVectors(name: "Lakes", kind: .areas, grid: 2700, classes: [.init(code: 351, name: "lake")],
                         features: [.init(classIndex: 0, name: "Phelps Lake", parts: [ring])], tolerances: [0])
        try m.addVectors(name: "Points", kind: .points, grid: 2700,
                         classes: [.init(code: 505, name: "peak"), .init(code: 501, name: "trailhead")],
                         features: [.init(classIndex: 0, name: "Static Peak", attribute: 3462,
                                          parts: [[(longitude: -110.83, latitude: 43.70)]]),
                                    .init(classIndex: 1, parts: [[(longitude: -110.79, latitude: 43.66)]])],
                         tolerances: [0])
        return m
    }

    func testWriteAndReadMap() throws {
        let trail = try Data(contentsOf: tetonTVR)
        let data = try sampleMap().attach(to: trail)
        let f = try TVRFile(data: data)
        XCTAssertEqual(f.warnings, [])
        let map = try XCTUnwrap(f.map)
        XCTAssertEqual(map.sources.count, 1)
        XCTAssertEqual(f.string(map.sources[0].attribution), "Test DEM")
        XCTAssertEqual(map.layers.map(\.layerKind), [.elevation, .classes, .lines, .areas, .points])
        XCTAssertEqual(f.mapSource(layer: 0).map { f.string($0.name) }, "DEM")
        XCTAssertNil(f.mapSource(layer: 1))
        XCTAssertEqual(map.layers[2].toleranceMM, [0, 10_000, 0, 0])
        let summary = try f.validateMap()
        XCTAssertEqual(summary.map(\.perLevel), [[59, 6], [16, 1], [1, 1], [1], [2]])
        _ = try f.validate()

        // The trail is unchanged.
        let plain = try TVRFile(contentsOf: tetonTVR)
        XCTAssertEqual(f.nodes, plain.nodes)
        XCTAssertEqual(f.edges, plain.edges)
        XCTAssertEqual(f.chunks, plain.chunks)
        XCTAssertEqual(Array(f.strings.prefix(plain.strings.count)), plain.strings)
        XCTAssertEqual(f.sections.suffix(2).map(\.type), ["GEOM", "MDAT"])
        XCTAssert(f.sections.filter { ["SRCS", "MLAY", "MCLS", "MTIL", "MDAT"].contains($0.type) }.allSatisfy { !$0.critical })

        // Elevation: level 0 as written, level 1 the mean of 4 x 4 cells, rounded half up.
        let e0 = try f.decodeRasterTile(map.layers[0].firstTile)
        let t0 = map.tiles[map.layers[0].firstTile]
        let col = Int(((180 - 110.8) * 3600).rounded()), row = Int(((90 - 43.7) * 3600).rounded())
        XCTAssertNil(e0[column: col % 256, row: row % 256])
        XCTAssertEqual(e0[column: col % 256 + 1, row: row % 256], 2003)
        XCTAssertEqual(e0[column: col % 256 + 9, row: row % 256 + 5], 2001) // 2000 + 27 - 25 - 45 % 4
        XCTAssertEqual(t0.bbox, MapFormat.tileBox(column: t0.column, row: t0.row, cellsPerDegree: 3600, gridUnits: 100_000))
        var sums: [Int: (Int, Int)] = [:]
        for j in 0 ..< 6 {
            for i in 0 ..< 10 where !(i == 0 && j == 0) {
                let key = ((row + j) / 4) * 100_000 + (col + i) / 4
                let v = 2000 + 3 * i - 5 * j - (i * j) % 4
                let old = sums[key] ?? (0, 0)
                sums[key] = (old.0 + v, old.1 + 1)
            }
        }
        var level1: [Int: Int32] = [:]
        for ti in map.layers[0].tileRange where map.tiles[ti].level == 1 {
            let t = map.tiles[ti]
            let r = try f.decodeRasterTile(ti)
            for j in 0 ..< 256 {
                for i in 0 ..< 256 {
                    if let v = r[column: i, row: j] { level1[(t.row * 256 + j) * 100_000 + t.column * 256 + i] = v }
                }
            }
        }
        XCTAssertEqual(level1.count, sums.count)
        for (key, (sum, n)) in sums {
            XCTAssertEqual(level1[key], Int32(floorDiv(2 * sum + n, 2 * n)))
        }

        // Classes: a tie at level 1 goes to the smaller index.
        let c1 = try f.decodeRasterTile(map.layers[1].firstTile + 1)
        XCTAssertEqual(c1.count, 1)
        XCTAssertEqual(c1.values[c1.hasData.firstIndex(of: true)!], 0)

        // Lines: all points at level 0, fewer at level 1.
        let full = try f.decodeVectorTile(map.layers[2].firstTile)
        let coarse = try f.decodeVectorTile(map.layers[2].firstTile + 1)
        XCTAssertEqual(full[0].parts[0].count, 50)
        XCTAssertEqual(full[0].parts[0][1], MapPoint(x: -11_079_960, y: 4_370_005))
        XCTAssertEqual(coarse[0].parts[0].count, 2)
        XCTAssertEqual(f.string(full[0].name), "Death Canyon Trail")
        // Areas: the closing point is implicit.
        let lake = try f.decodeVectorTile(map.layers[3].firstTile)[0]
        XCTAssertEqual(lake.parts[0], [MapPoint(x: -11_080_000, y: 4_370_000), MapPoint(x: -11_079_000, y: 4_370_000),
                                       MapPoint(x: -11_079_000, y: 4_371_000)])
        // Points keep their attribute.
        let points = try f.decodeVectorTile(map.layers[4].firstTile)
        XCTAssertEqual(points.map(\.attribute).sorted(), [0, 3462])
        XCTAssertEqual(f.mapTiles(layer: 4, level: 0, intersecting: f.box(longitude: -110.83, latitude: 43.70, radius: 50)),
                       [map.layers[4].firstTile])
    }

    func testFeatureGoesToTheTileOfItsCenter() throws {
        var m = MapData()
        let line = [(longitude: -110.999, latitude: 43.70), (longitude: -110.70, latitude: 43.70)]
        try m.addVectors(name: "Roads", kind: .lines, grid: 2700, classes: [.init(code: 214)],
                         features: [.init(classIndex: 0, parts: [line])], tolerances: [0])
        let f = try TVRFile(data: try m.attach(to: try Data(contentsOf: tetonTVR)))
        let map = try XCTUnwrap(f.map)
        XCTAssertEqual(map.tiles.count, 1)
        let t = map.tiles[0]
        let cx = (Int(t.bbox.minX) + Int(t.bbox.maxX)) / 2
        XCTAssertEqual(t.column, (cx + 180 * 100_000) * 2700 / (256 * 100_000))
        XCTAssertEqual(try f.validateMap().count, 1)
    }

    func testSimplifyKeepsEndsAndFarPoints() {
        let pts: [MapData.XY] = [(0, 0), (100, 1), (200, 0), (300, 500), (400, 0)]
        XCTAssertEqual(MapData.simplify(pts, 0, 100_000).count, 5)
        let s = MapData.simplify(pts, 5, 100_000) // 1 grid unit is about 1.1 m
        XCTAssertEqual(s.map { $0.x }, [0, 200, 300, 400])
    }

    func testTetonMapFile() throws {
        let f = try TVRFile(contentsOf: tetonMapTVR)
        XCTAssertEqual(f.warnings, [])
        let map = try XCTUnwrap(f.map)
        XCTAssertEqual(map.sources.count, 5)
        XCTAssertEqual(map.tiles.count, 94)
        let summary = try f.validateMap()
        XCTAssertEqual(summary.map(\.name), ["Elevation", "Land cover", "Water areas", "Fire perimeters", "Streams",
                                             "Roads", "Paths", "Points"])
        XCTAssertEqual(summary.map(\.perLevel), [[1_245_459, 79104, 5254], [138_398, 9059, 666], [108, 87], [0, 0],
                                                 [229, 166], [53, 53], [95, 95], [50]])
        XCTAssertEqual(summary.map(\.bytes), [461_956, 41727, 7249, 0, 10211, 1098, 11244, 347])
        XCTAssert(map.classes.allSatisfy { MapFormat.knownCode($0.code) == $0.code })
        XCTAssert(map.classes.contains { $0.code == 501 })

        // The trail is the same as in the file without map.
        let plain = try TVRFile(contentsOf: tetonTVR)
        for type in ["NODE", "EDGE", "RTEL", "LEVL", "CHNK", "GEOM"] {
            let a = f.sections.first { $0.type == type }!, b = plain.sections.first { $0.type == type }!
            XCTAssertEqual(f.data[a.offset ..< a.offset + a.length], plain.data[b.offset ..< b.offset + b.length], type)
        }
    }

    /// Decoding and encoding every tile of the prototype's file gives its payloads back.
    func testTetonTilesEncodeLikeThePrototype() throws {
        let f = try TVRFile(contentsOf: tetonMapTVR)
        let map = try XCTUnwrap(f.map)
        let reproduces = try zlibReproduces(f)
        for (ti, t) in map.tiles.enumerated() {
            let layer = map.layers[t.layer]
            let kind = try XCTUnwrap(layer.layerKind)
            let payload = try f.mapTilePayload(ti)
            if kind.isRaster {
                let r = try f.decodeRasterTile(ti)
                let (bytes, count) = try MapCodec.encodeRaster(kind, r.values.map { Int64($0) }, r.hasData)
                XCTAssertEqual(bytes, payload, "tile \(ti)")
                XCTAssertEqual(count, t.count)
            } else {
                let features = try f.decodeVectorTile(ti).map { ft in
                    MapCodec.GridFeature(classIndex: ft.classIndex, name: ft.name, attribute: ft.attribute,
                                         parts: ft.parts.map { $0.map { (x: Int64($0.x), y: Int64($0.y)) } })
                }
                let bytes = MapCodec.encodeVectors(kind, features, origin: (Int64(t.bbox.minX), Int64(t.bbox.minY)),
                                                   wrapSpan: 36_000_000)
                XCTAssertEqual(bytes, payload, "tile \(ti)")
            }
            if reproduces, t.compression == MapFormat.compressionZlib {
                let start = map.dataRange.lowerBound + t.dataOffset
                XCTAssertEqual(Zlib.compress(payload), Array(f.data[start ..< start + t.dataLength]), "tile \(ti)")
            }
        }
    }

    func testManifestGivesThePrototypesFile() throws {
        let map = try MapData(manifest: mapSample.appendingPathComponent("manifest.json"))
        XCTAssertEqual(map.layers.map(\.name), ["Elevation", "Land cover", "Water areas", "Streams", "Roads", "Paths",
                                                "Points"])
        let data = try map.attach(to: try Data(contentsOf: tetonTVR))
        try assertSameFile(data, try Data(contentsOf: mapSample.appendingPathComponent("string-lake.tvr")))
        let f = try TVRFile(data: data)
        XCTAssertEqual(try f.validateMap()[3].perLevel, [8, 5]) // intermittent streams left out of level 1
    }

    func testAttachReplacesAMap() throws {
        let sample = try Data(contentsOf: mapSample.appendingPathComponent("string-lake.tvr"))
        var m = MapData()
        try m.addVectors(name: "Points", kind: .points, grid: 2700, classes: [.init(code: 501, name: "trailhead")],
                         features: [.init(classIndex: 0, name: "TH", parts: [[(longitude: -110.73, latitude: 43.79)]])],
                         tolerances: [0])
        let f = try TVRFile(data: try m.attach(to: sample))
        XCTAssertEqual(f.map?.layers.count, 1)
        XCTAssertEqual(try f.validateMap().map(\.perLevel), [[1]])
        let plain = try TVRFile(contentsOf: tetonTVR)
        let a = f.sections.first { $0.type == "GEOM" }!, b = plain.sections.first { $0.type == "GEOM" }!
        XCTAssertEqual(f.data[a.offset ..< a.offset + a.length], plain.data[b.offset ..< b.offset + b.length])
        // Without compression every tile is stored as it is.
        m.compress = false
        let g = try TVRFile(data: try m.attach(to: sample))
        XCTAssert(g.map!.tiles.allSatisfy { $0.compression == MapFormat.compressionNone })
        _ = try g.validateMap()
    }

    func testBrokenMapIsIgnoredButTheTrailStillReads() throws {
        var bytes = [UInt8](try Data(contentsOf: mapSample.appendingPathComponent("string-lake.tvr")))
        let f = try TVRFile(data: Data(bytes))
        let mlay = f.sections.first { $0.type == "MLAY" }!
        bytes[mlay.offset + 36] &+= 1 // tile count of layer 0
        let broken = try TVRFile(data: resealed(bytes))
        XCTAssertNil(broken.map)
        XCTAssertEqual(broken.warnings.count, 1)
        XCTAssert(broken.warnings[0].hasPrefix("map ignored"), broken.warnings[0])
        _ = try broken.validate()

        // A damaged tile payload is found when the tile is decoded.
        var bytes2 = [UInt8](try Data(contentsOf: mapSample.appendingPathComponent("string-lake.tvr")))
        let mdat = f.sections.first { $0.type == "MDAT" }!
        let t = f.map!.tiles[0]
        XCTAssertEqual(t.compression, MapFormat.compressionZlib)
        bytes2[mdat.offset + t.dataOffset + t.dataLength / 2] ^= 0x55
        let damaged = try TVRFile(data: resealed(bytes2))
        XCTAssertNotNil(damaged.map)
        XCTAssertThrowsError(try damaged.decodeRasterTile(0))
        XCTAssertThrowsError(try damaged.validateMap())
    }

    // MARK: Junctions

    func testLoadingAFileAndWritingItAgainGivesTheSameBytes() throws {
        let file = try TVRFile(contentsOf: tetonTVR)
        let net = try TrailNetwork(file: file)
        XCTAssertEqual(net.edges.count, file.edges.count)
        XCTAssert(try net.serialize(options: file.writeOptions) == file.data)
    }

    func testJunctionsWithSidePathsSplitTheTrail() throws {
        let net = try TrailNetwork()
        let a = try net.addNode((-110.80, 43.70, 2000))
        let b = try net.addNode((-110.78, 43.70, 2100))
        let trail = try net.addEdge([(-110.80, 43.70, 2000), (-110.79, 43.70, 2040), (-110.78, 43.70, 2100)],
                                    from: a, to: b, name: "Crest")
        net.addRoute(name: "North", entries: [RouteEntry(edge: trail)])
        net.addRoute(name: "South", entries: [RouteEntry(edge: trail, reversed: true)])
        let before = try TVRFile(data: try net.serialize())
        let paths = [
            SidePath(name: "Alpha Trail", points: [(-110.795, 43.7001), (-110.795, 43.705)]), // ends 11 m off
            SidePath(name: "Beta Road", points: [(-110.785, 43.699), (-110.785, 43.701)]), // crosses
            SidePath(name: "Crest", points: [(-110.799, 43.70005), (-110.796, 43.70005)]), // the trail itself
            SidePath(name: "Far", points: [(-110.79, 43.72), (-110.79, 43.73)]),
            SidePath(name: "", points: [(-110.79995, 43.7001), (-110.79995, 43.71)]), // 4 m from the start node
            SidePath(name: "Beta Road", points: [(-110.7851, 43.70005), (-110.7851, 43.702)]), // same junction
        ]
        let found = try net.addJunctions(paths)
        XCTAssertEqual(found.map(\.names), [["Alpha Trail"], ["Beta Road"], []])
        XCTAssertEqual(found.map(\.split), [true, true, false])
        XCTAssertEqual(found[2].node, a)
        XCTAssertEqual(net.nodes.count, 4)
        XCTAssertEqual(net.edges.count, 3)
        XCTAssertEqual(net.routes[0].entries, [RouteEntry(edge: 0), RouteEntry(edge: 2), RouteEntry(edge: 1)])
        XCTAssertEqual(net.routes[1].entries, [RouteEntry(edge: 1, reversed: true), RouteEntry(edge: 2, reversed: true),
                                               RouteEntry(edge: 0, reversed: true)])
        let alpha = net.nodes[found[0].node]
        XCTAssertEqual(alpha.position, GridPoint(x: -11_079_500, y: 4_370_000, z: 2020))
        XCTAssertEqual(alpha.tags.map { "\($0.key)=\($0.value)" }, ["junction=yes", "branch=Alpha Trail"])
        XCTAssertEqual(net.nodes[a].tags.map { "\($0.key)=\($0.value)" }, ["junction=yes"])

        let after = try TVRFile(data: try net.serialize())
        _ = try after.validate()
        XCTAssertEqual(Double(after.routes[0].lengthMM), Double(before.routes[0].lengthMM), accuracy: 1000)
        XCTAssertEqual(after.tags(.node, index: found[1].node).first { $0.key == "branch" }?.value, "Beta Road")

        // Running it again finds the same places and adds nothing.
        let again = try net.addJunctions(paths)
        XCTAssertEqual(again.map(\.split), [false, false, false])
        XCTAssertEqual(net.edges.count, 3)
        XCTAssertEqual(net.nodes[found[0].node].tags.count, 2)
    }

    func testJunctionsOfTheSampleMap() throws {
        let file = try TVRFile(contentsOf: tetonTVR)
        let map = try MapData(manifest: mapSample.appendingPathComponent("manifest.json"))
        XCTAssertFalse(map.sidePaths.isEmpty)
        let net = try TrailNetwork(file: file)
        let found = try net.addJunctions(map.sidePaths)
        XCTAssertFalse(found.isEmpty)
        let out = try TVRFile(data: try map.attach(to: try net.serialize(options: file.writeOptions)))
        _ = try out.validate()
        XCTAssertEqual(try out.validateMap().count, 7)
        for j in found {
            XCTAssert(out.tags(.node, index: j.node).contains { $0.key == "junction" && $0.value == "yes" })
        }
        let length = { (f: TVRFile) in f.edges.reduce(0.0) { $0 + Double($1.lengthMM) / 1000 } }
        XCTAssertEqual(length(out), length(file), accuracy: Double(2 * found.count))
    }
}
