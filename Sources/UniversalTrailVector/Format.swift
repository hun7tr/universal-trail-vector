import Foundation

/// Constants of the `.tvr` format (SPEC.md sections 3 and 4).
public enum TVRFormat {
    public static let magic: [UInt8] = [0x89, 0x54, 0x56, 0x52, 0x0D, 0x0A, 0x1A, 0x0A]
    public static let versionMajor: UInt16 = 0
    public static let versionMinor: UInt16 = 2
    /// Draft minor versions this reader understands (SPEC.md 3.1). 0.1 has no
    /// gaps in routes and no route roles.
    public static let readableMinorVersions: Set<UInt16> = [1, 2]

    static let headerSize = 64
    static let sectionEntrySize = 32
    static let nodeRecordSize = 24
    static let edgeRecordSize = 64
    static let routeRecordSize = 48
    static let levelRecordSize = 16
    static let chunkRecordSize = 64
    static let tagRecordSize = 16
    static let routeEntrySize = 4

    static let flagElevation: UInt32 = 1
    static let sectionCritical: UInt32 = 1

    /// Level-0 segments should not be longer than this (SPEC.md section 6).
    public static let maxSegmentMeters = 1000.0
    /// Upper limit for vertices in one chunk (SPEC.md 4.8).
    public static let maxChunkVertices = 65_536
}

/// Four-character section types.
enum SectionType {
    static let strings = fourCC("STRS")
    static let tags = fourCC("TAGS")
    static let nodes = fourCC("NODE")
    static let edges = fourCC("EDGE")
    static let routes = fourCC("ROUT")
    static let routeEntries = fourCC("RTEL")
    static let levels = fourCC("LEVL")
    static let chunks = fourCC("CHNK")
    static let geometry = fourCC("GEOM")

    static let required: [UInt32] = [strings, nodes, edges, routes, routeEntries, levels, chunks, geometry]

    static func fourCC(_ s: String) -> UInt32 {
        let b = Array(s.utf8)
        precondition(b.count == 4)
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }

    static func name(_ v: UInt32) -> String {
        let bytes = [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)]
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// An error in a `.tvr` file or in its use.
public struct TVRError: Error, CustomStringConvertible, Equatable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// A vertex on the file's integer grid: longitude and latitude in units of
/// 10^-p degrees, elevation in units of 10^-q meters.
public struct GridPoint: Hashable {
    public var x: Int32
    public var y: Int32
    public var z: Int32
    public init(x: Int32, y: Int32, z: Int32) {
        self.x = x
        self.y = y
        self.z = z
    }
    func sameHorizontal(_ o: GridPoint) -> Bool { x == o.x && y == o.y }
}

/// Bounding box in grid units.
public struct BBox: Hashable {
    public var minX: Int32
    public var minY: Int32
    public var maxX: Int32
    public var maxY: Int32

    public init(minX: Int32, minY: Int32, maxX: Int32, maxY: Int32) {
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
    }

    init<S: Sequence>(points: S) where S.Element == GridPoint {
        var b = BBox(minX: .max, minY: .max, maxX: .min, maxY: .min)
        for p in points {
            b.minX = min(b.minX, p.x)
            b.minY = min(b.minY, p.y)
            b.maxX = max(b.maxX, p.x)
            b.maxY = max(b.maxY, p.y)
        }
        self = b
    }

    public func intersects(_ o: BBox) -> Bool {
        minX <= o.maxX && o.minX <= maxX && minY <= o.maxY && o.minY <= maxY
    }
}

public struct NodeRecord: Hashable {
    public var id: UInt64
    public var point: GridPoint
    public var flags: UInt32
}

public struct EdgeRecord: Hashable {
    public var id: UInt64
    public var startNode: Int
    public var endNode: Int
    public var name: Int
    public var flags: UInt32
    public var lengthMM: UInt64
    public var ascentDM: UInt32
    public var descentDM: UInt32
    public var vertexCount: Int
    public var bbox: BBox

    /// Bits 0-3 of `flags`; 0 is a polyline of straight segments.
    public var geometryKind: UInt32 { flags & 0xF }
}

/// What a route is (SPEC.md 4.6). Stored in bits 0-3 of the route flags.
public enum RouteRole: UInt32, CaseIterable, Hashable, Sendable {
    /// Not stated (also used for unknown values 7 to 15 and for 0.1 files).
    case none = 0
    /// A complete trail; several main routes are peers.
    case main = 1
    /// An alternate that leaves its parent and rejoins it.
    case detour = 2
    /// An alternate start or end: one end on the parent, the other elsewhere.
    case terminus = 3
    /// A side trail to a town, trailhead, road or resupply.
    case access = 4
    /// A named part of the route given in `partOf`, such as a state or a stage.
    case section = 5
    /// A collection of routes, without entries of its own.
    case group = 6

    /// The role stored in route flags; unknown values read as `.none`.
    public init(flags: UInt32) {
        self = RouteRole(rawValue: flags & 0xF) ?? RouteRole.none
    }

    /// The name used in reports and JSON: "main", "detour", ... ("" for none).
    public var name: String {
        switch self {
        case .none: return ""
        case .main: return "main"
        case .detour: return "detour"
        case .terminus: return "terminus"
        case .access: return "access"
        case .section: return "section"
        case .group: return "group"
        }
    }

    public init?(name: String) {
        guard let r = RouteRole.allCases.first(where: { $0.name == name && $0 != RouteRole.none }) else { return nil }
        self = r
    }
}

public struct RouteRecord: Hashable {
    public var id: UInt64
    public var name: Int
    public var flags: UInt32
    /// Index of the parent route if this route is an alternate, otherwise nil.
    public var alternateOf: Int?
    public var firstEntry: Int
    public var entryCount: Int
    /// Index of the route this one is part of (a section's route, or a group), otherwise nil.
    public var partOf: Int?
    public var lengthMM: UInt64
    public var ascentDM: UInt32
    public var descentDM: UInt32

    public var role: RouteRole { RouteRole(flags: flags) }
    public var entryRange: Range<Int> { firstEntry ..< firstEntry + entryCount }
}

public struct RouteEntry: Hashable {
    public var edge: Int
    public var reversed: Bool
    /// The entry does not continue where the previous one ended: the source
    /// data has a hole there (SPEC.md 4.5). Never set on a route's first entry.
    public var gapBefore: Bool
    public init(edge: Int, reversed: Bool = false, gapBefore: Bool = false) {
        self.edge = edge
        self.reversed = reversed
        self.gapBefore = gapBefore
    }
}

public struct LevelRecord: Hashable {
    public var toleranceMM: UInt32
    public var firstChunk: Int
    public var chunkCount: Int
    public var flags: UInt32
    public var chunkRange: Range<Int> { firstChunk ..< firstChunk + chunkCount }
}

public struct ChunkRecord: Hashable {
    public var geomOffset: Int
    public var geomLength: Int
    public var edge: Int
    public var firstVertex: Int
    public var vertexCount: Int
    public var anchor: GridPoint
    public var startMM: UInt64
    public var bbox: BBox
}

public struct TagRecord: Hashable {
    public enum Kind: UInt32 { case file = 0, node = 1, edge = 2, route = 3 }
    public var kind: UInt32
    public var index: Int
    public var key: Int
    public var value: Int
}
