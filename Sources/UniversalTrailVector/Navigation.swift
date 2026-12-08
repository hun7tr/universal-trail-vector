import Foundation

/// A point on the trail network: an edge and a distance along it (SPEC.md 1.5).
public struct TrailPosition: Hashable {
    /// Index of the edge in the file.
    public var edge: Int
    /// Distance from the edge's start node along its level-0 geometry, meters.
    public var distance: Double
    /// Horizontal distance between the query point and the trail, meters.
    public var offTrail: Double
    /// The point on the trail.
    public var longitude: Double
    public var latitude: Double
}

extension TVRFile {
    /// Finds the nearest point on the trail network within `radius` meters,
    /// decoding only the level-0 chunks near the query point.
    public func nearestPosition(longitude: Double, latitude: Double, radius: Double = 200) throws -> TrailPosition? {
        let scale = Geodesy.metersPerDegree(latitude: latitude)
        let candidates = chunkIndices(level: 0, intersecting: box(longitude: longitude, latitude: latitude, radius: radius))
        var best: TrailPosition?
        var vs: [GridPoint] = []
        try data.withUnsafeBytes { raw in
            for ci in candidates {
                let c = chunks[ci]
                vs.removeAll(keepingCapacity: true)
                try decode(c, raw, into: &vs)
                var along = Double(c.startMM) / 1000
                var (ax, ay) = local(vs[0], longitude, latitude, scale)
                for k in 1 ..< vs.count {
                    let (bx, by) = local(vs[k], longitude, latitude, scale)
                    let dx = bx - ax, dy = by - ay
                    let l2 = dx * dx + dy * dy
                    let t = l2 == 0 ? 0.0 : max(0.0, min(1.0, -(ax * dx + ay * dy) / l2))
                    let px = ax + t * dx, py = ay + t * dy
                    let d = (px * px + py * py).squareRoot()
                    let segment = segmentMeters(vs[k - 1], vs[k])
                    if d <= radius, d < (best?.offTrail ?? .infinity) {
                        best = TrailPosition(edge: c.edge, distance: along + t * segment, offTrail: d,
                                             longitude: longitude + px / scale.lon, latitude: latitude + py / scale.lat)
                    }
                    along += segment
                    (ax, ay) = (bx, by)
                }
            }
        }
        return best
    }

    /// Local east/north meters of a vertex relative to a reference point.
    @inline(__always) private func local(_ p: GridPoint, _ lon: Double, _ lat: Double,
                                         _ scale: (lat: Double, lon: Double)) -> (Double, Double)
    {
        var dLon = Double(p.x) / gridUnitsPerDegree - lon
        if dLon >= 180 { dLon -= 360 } else if dLon < -180 { dLon += 360 }
        return (dLon * scale.lon, (Double(p.y) / gridUnitsPerDegree - lat) * scale.lat)
    }

    /// Distances in meters from the start of a route to a trail position, one
    /// per time the route passes the position's edge (usually one).
    public func routeDistances(route: Int, to position: TrailPosition) -> [Double] {
        let r = routes[route]
        var offset = 0.0
        var out: [Double] = []
        for entry in routeEntries[r.firstEntry ..< r.firstEntry + r.entryCount] {
            let length = Double(edges[entry.edge].lengthMM) / 1000
            if entry.edge == position.edge {
                out.append(offset + (entry.reversed ? length - position.distance : position.distance))
            }
            offset += length
        }
        return out
    }

    /// Routes that use an edge, for example to list the alternatives at a junction.
    public func routes(usingEdge edge: Int) -> [Int] {
        routes.indices.filter { ri in
            let r = routes[ri]
            return routeEntries[r.firstEntry ..< r.firstEntry + r.entryCount].contains { $0.edge == edge }
        }
    }
}
