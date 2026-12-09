import Foundation

// Map layers: SPEC.md 1.7, 4.10 to 4.14, 5.3 to 5.5 and Appendix A.

/// What a map layer holds (SPEC.md 4.11).
public enum MapLayerKind: UInt32, CaseIterable, Codable {
    /// A raster of elevations in steps of `valueUnitMM`.
    case elevation = 1
    /// A raster of class indices (for example land cover).
    case classes = 2
    case lines = 3
    case areas = 4
    case points = 5

    public var name: String {
        switch self {
        case .elevation: return "elevation"
        case .classes: return "classes"
        case .lines: return "lines"
        case .areas: return "areas"
        case .points: return "points"
        }
    }

    public init?(name: String) {
        guard let k = MapLayerKind.allCases.first(where: { $0.name == name }) else { return nil }
        self = k
    }

    public var isRaster: Bool { self == .elevation || self == .classes }

    /// Fewest points of one part: a line has 2, a ring 3, a point 1.
    var minimumPoints: Int {
        switch self {
        case .lines: return 2
        case .areas: return 3
        default: return 1
        }
    }
}

/// Constants of the map sections.
public enum MapFormat {
    /// Cells per tile side.
    public static let tileSize = 256
    /// Levels per layer: level k has 4^k level-0 cells per side.
    public static let maxLevels = 4
    /// Largest `raw_length` of a compressed tile.
    public static let maxRawLength = 16 * 1024 * 1024
    /// Largest grid (cells per degree) this implementation reads: cells of
    /// about 7 mm.
    public static let maxGrid = 1 << 24

    static let sourceRecordSize = 24
    static let layerRecordSize = 64
    static let classRecordSize = 16
    static let tileRecordSize = 56

    public static let compressionNone: UInt8 = 0
    public static let compressionZlib: UInt8 = 1

    /// The class codes of Appendix A with short names.
    public static let classNames: [UInt32: String] = [
        100: "land cover, other", 110: "coniferous forest", 111: "spruce-fir forest", 112: "Douglas-fir forest",
        113: "lodgepole pine forest", 114: "ponderosa pine forest", 115: "pinyon-juniper woodland",
        116: "subalpine woodland", 120: "broadleaf forest", 121: "aspen forest", 122: "riparian forest",
        123: "oak woodland", 130: "mixed forest", 140: "shrubland", 141: "sagebrush steppe", 142: "desert scrub",
        150: "grassland or meadow", 151: "alpine tundra", 152: "herbaceous wetland", 160: "rock, scree or barren",
        161: "sand or dunes", 170: "snow or ice", 180: "open water", 190: "developed", 191: "cropland or pasture",
        200: "path, other", 201: "trail or footpath", 202: "paved footway", 203: "track", 204: "steps",
        205: "bridleway", 206: "cycleway", 210: "road, other", 211: "motorway", 212: "major road",
        213: "secondary road", 214: "minor road", 215: "service road",
        300: "water line, other", 301: "stream, perennial", 302: "stream, intermittent", 303: "canal or ditch",
        304: "connector",
        350: "water area, other", 351: "lake or pond", 352: "lake or pond, intermittent", 353: "reservoir",
        354: "river", 355: "wetland", 356: "glacier or permanent snowfield",
        400: "burned area, other", 401: "wildfire", 402: "prescribed fire",
        500: "point, other", 501: "trailhead", 502: "campsite", 503: "drinking water", 504: "spring", 505: "peak",
        506: "pass or saddle", 507: "viewpoint", 508: "waterfall", 509: "parking", 510: "toilet",
        511: "shelter or hut", 512: "information",
    ]

    /// The code itself if it is in Appendix A, else its fallback
    /// (`code − code mod 10`, then `code − code mod 50`), else nil.
    public static func knownCode(_ code: UInt32) -> UInt32? {
        for c in [code, code - code % 10, code - code % 50] where classNames[c] != nil { return c }
        return nil
    }

    /// Bounding box of tile (`column`, `row`) on a grid of `cellsPerDegree`
    /// cells, in units of 1/`gridUnits` degree, rounded outward (SPEC.md 4.13).
    public static func tileBox(column: Int, row: Int, cellsPerDegree n: Int, gridUnits cs: Int) -> BBox {
        let t = tileSize
        return BBox(minX: Int32(floorDiv(cs * (t * column - 180 * n), n)),
                    minY: Int32(floorDiv(cs * (90 * n - t * (row + 1)), n)),
                    maxX: Int32(ceilDiv(cs * (t * (column + 1) - 180 * n), n)),
                    maxY: Int32(ceilDiv(cs * (90 * n - t * row), n)))
    }
}

extension SectionType {
    static let mapSources = fourCC("SRCS")
    static let mapLayers = fourCC("MLAY")
    static let mapClasses = fourCC("MCLS")
    static let mapTiles = fourCC("MTIL")
    static let mapData = fourCC("MDAT")

    static let map: [UInt32] = [mapSources, mapLayers, mapClasses, mapTiles, mapData]
}

@inline(__always) func floorDiv(_ a: Int, _ b: Int) -> Int {
    let q = a / b
    return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
}

@inline(__always) func ceilDiv(_ a: Int, _ b: Int) -> Int { -floorDiv(-a, b) }

@inline(__always) func floorMod(_ a: Int, _ b: Int) -> Int { a - b * floorDiv(a, b) }

// MARK: - Records

/// A data source of the map (`SRCS`, SPEC.md 4.10). Fields are string indices.
public struct MapSourceRecord: Hashable {
    public var name: Int
    public var license: Int
    public var attribution: Int
    public var date: Int
    public var url: Int
    public var flags: UInt32
}

/// A map layer (`MLAY`, SPEC.md 4.11).
public struct MapLayerRecord: Hashable {
    /// The raw kind; see `layerKind` for the kinds this reader knows.
    public var kind: UInt32
    public var name: Int
    /// Index into the sources, nil for none.
    public var source: Int?
    public var flags: UInt32
    public var firstClass: Int
    public var classCount: Int
    /// Level-0 cells per degree.
    public var grid: Int
    public var levelCount: Int
    public var firstTile: Int
    public var tileCount: Int
    /// Elevation step in millimeters (elevation layers only).
    public var valueUnitMM: Int32
    /// Simplification tolerance per level in millimeters (vector layers).
    public var toleranceMM: [UInt32]

    public var layerKind: MapLayerKind? { MapLayerKind(rawValue: kind) }
    public var classRange: Range<Int> { firstClass ..< firstClass + classCount }
    public var tileRange: Range<Int> { firstTile ..< firstTile + tileCount }
    /// Cells per degree at `level`.
    public func cellsPerDegree(level: Int) -> Int { grid >> (2 * level) }
}

/// A class of a map layer (`MCLS`, SPEC.md 4.12).
public struct MapClassRecord: Hashable {
    /// Code from Appendix A.
    public var code: UInt32
    /// String index of the source's name of the class.
    public var name: Int
    /// String index of the source's own code.
    public var sourceCode: Int
    public var flags: UInt32
}

/// A tile of a map layer (`MTIL`, SPEC.md 4.13).
public struct MapTileRecord: Hashable {
    /// Offset of the payload in `MDAT`.
    public var dataOffset: Int
    public var dataLength: Int
    public var rawLength: Int
    public var layer: Int
    public var level: Int
    public var compression: UInt8
    /// Cells with data (rasters) or features (vectors).
    public var count: Int
    public var column: Int
    public var row: Int
    public var bbox: BBox
}

/// A point of a vector feature on the file's grid.
public struct MapPoint: Hashable {
    public var x: Int32
    public var y: Int32
    public init(x: Int32, y: Int32) {
        self.x = x
        self.y = y
    }
}

/// A decoded vector feature.
public struct MapFeature: Hashable {
    /// Index of the class within its layer.
    public var classIndex: Int
    /// String index of the name (0: no name).
    public var name: Int
    /// For example the year of a fire or the elevation of a peak in meters.
    public var attribute: UInt32
    /// Lines: one or more lines. Areas: outer ring, then holes, closed
    /// implicitly. Points: one part with one point.
    public var parts: [[MapPoint]]
}

/// A decoded raster tile: 256 x 256 cells, row by row from north to south,
/// each row from west to east.
public struct MapRasterTile: Hashable {
    /// Elevation in steps of the layer's `valueUnitMM`, or a class index.
    public var values: [Int32]
    public var hasData: [Bool]
    /// Cells with data.
    public var count: Int

    public subscript(column column: Int, row row: Int) -> Int32? {
        let i = row * MapFormat.tileSize + column
        return hasData[i] ? values[i] : nil
    }
}

/// The map sections of a file, parsed and checked for structure when the file
/// is opened. Tile payloads are decoded on demand.
public struct TVRMap {
    public let sources: [MapSourceRecord]
    public let layers: [MapLayerRecord]
    public let classes: [MapClassRecord]
    public let tiles: [MapTileRecord]
    /// `MDAT` within the file's data.
    let dataRange: Range<Int>

    /// The classes of a layer.
    public func classes(layer: Int) -> ArraySlice<MapClassRecord> { classes[layers[layer].classRange] }
}
