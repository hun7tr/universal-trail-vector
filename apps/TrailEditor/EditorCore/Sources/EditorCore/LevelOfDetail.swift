import Foundation

/// Display levels of detail for the editor. The same nested Douglas–Peucker
/// as the file format (SPEC.md 1.4, 8.1), computed from the editable
/// geometry so the map can show the whole trail at any zoom.
public struct EdgeLOD: Sendable {
    public let points: [Coordinate]
    /// Douglas–Peucker importance per vertex in meters.
    public let importance: [Double]

    public init(points: [Coordinate]) {
        self.points = points
        importance = Geodesy.importance(points)
    }

    /// Vertex indices kept at a tolerance in meters (0 keeps all).
    public func indices(tolerance: Double) -> [Int] {
        guard tolerance > 0 else { return Array(points.indices) }
        return importance.indices.filter { importance[$0] > tolerance }
    }

    public func count(tolerance: Double) -> Int {
        guard tolerance > 0 else { return points.count }
        return importance.reduce(0) { $0 + ($1 > tolerance ? 1 : 0) }
    }
}

public enum DisplayLevels {
    /// Level tolerances in meters, as in the default file settings.
    public static let tolerances: [Double] = [0, 10, 40, 160, 640, 2560]

    /// The coarsest level whose tolerance is below the ground size of one
    /// screen point (SPEC.md section 9).
    public static func tolerance(metersPerPoint: Double) -> Double {
        tolerances.last { $0 <= metersPerPoint } ?? 0
    }
}

/// Caches `EdgeLOD` per edge and recomputes only edges whose geometry changed.
public final class LODCache: @unchecked Sendable {
    private var cache: [TrailID: EdgeLOD] = [:]
    private let lock = NSLock()

    public init() {}

    public func lod(for edge: TrailEdge) -> EdgeLOD {
        lock.lock()
        if let c = cache[edge.id], c.points == edge.points {
            lock.unlock()
            return c
        }
        lock.unlock()
        let lod = EdgeLOD(points: edge.points)
        lock.lock()
        cache[edge.id] = lod
        lock.unlock()
        return lod
    }

    /// Drops entries for edges that no longer exist.
    public func prune(keeping ids: Set<TrailID>) {
        lock.lock()
        cache = cache.filter { ids.contains($0.key) }
        lock.unlock()
    }

    /// Vertices kept per display level for the whole network.
    public func counts(for network: TrailNetwork) -> [(tolerance: Double, vertices: Int)] {
        let lods = network.edges.map { lod(for: $0) }
        return DisplayLevels.tolerances.map { tol in (tol, lods.reduce(0) { $0 + $1.count(tolerance: tol) }) }
    }
}
