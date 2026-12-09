import Foundation

/// Settings for writing a `.tvr` file (SPEC.md 8.2).
public struct TVRWriteOptions: Hashable, Codable, Sendable {
    /// Coordinate precision `p` (5 to 7).
    public var coordPrecision: Int = 5
    /// Elevation precision `q` (0 to 2).
    public var elevationPrecision: Int = 0
    /// Tolerances of the levels of detail above level 0, meters.
    /// Finer levels than 160 m do not pay off (SPEC.md 8.1).
    public var levelTolerances: [Double] = [160, 640, 2560]
    /// Maximum vertices per chunk.
    public var maxChunkVertices: Int = 1024
    /// Informative tolerance of level 0 relative to the source, meters.
    public var level0Tolerance: Double = 1

    public init() {}
}

/// Settings for importing GPX.
public struct GPXImportOptions: Hashable, Codable, Sendable {
    /// Douglas–Peucker tolerance for level 0, meters; 0 keeps every point.
    public var simplifyMeters: Double = 1
    /// Grid used to decide which line ends are the same node.
    public var coordPrecision: Int = 5

    public init() {}
}

/// What a `.tvr` file contained, besides the network, for display.
public struct TVRFileInfo: Hashable, Sendable {
    public struct Level: Hashable, Sendable {
        public var toleranceMeters: Double
        public var chunkCount: Int
        public var vertexCount: Int
        public var payloadBytes: Int
    }

    public struct Section: Hashable, Sendable {
        public var type: String
        public var bytes: Int
        public var records: Int
    }

    public var byteCount: Int
    public var versionMajor: Int
    public var versionMinor: Int
    public var coordPrecision: Int
    public var elevationPrecision: Int
    public var hasElevation: Bool
    public var levels: [Level]
    public var sections: [Section]
    public var warnings: [String]
}

/// The result of reading a `.tvr` file.
public struct TVRReadResult: Sendable {
    public var network: TrailNetwork
    public var info: TVRFileInfo
    /// Write options that reproduce the file's grid and levels.
    public var options: TVRWriteOptions
}

/// The narrow interface between the editor and the file format. The app
/// only talks to this protocol; `TrailCodecs.current` picks the
/// implementation, today `PackageCodec` on top of the UniversalTrailVector
/// package.
public protocol TrailCodec: Sendable {
    func readTVR(_ data: Data) throws -> TVRReadResult
    func writeTVR(_ network: TrailNetwork, options: TVRWriteOptions) throws -> Data
    func importGPX(_ data: Data, options: GPXImportOptions) throws -> TrailNetwork
    func exportGPX(_ network: TrailNetwork) throws -> Data
}

public enum TrailCodecs {
    public static var current: any TrailCodec { PackageCodec() }
}

/// An error with a message for the user.
public struct TrailFileError: LocalizedError, CustomStringConvertible, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
    public var errorDescription: String? { message }
}
