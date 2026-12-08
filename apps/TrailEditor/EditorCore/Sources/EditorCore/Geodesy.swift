import Foundation

/// Distances and simplification, following SPEC.md sections 6 and 8.1.
public enum Geodesy {
    static let a = 6378137.0
    static let f = 1 / 298.257223563
    static let e2 = f * (2 - f)

    /// Normative segment distance in meters (SPEC.md section 6).
    public static func distance(_ p: Coordinate, _ q: Coordinate) -> Double {
        distance(lon1: p.lon, lat1: p.lat, lon2: q.lon, lat2: q.lat)
    }

    public static func distance(lon1: Double, lat1: Double, lon2: Double, lat2: Double) -> Double {
        let p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180
        var dl = (lon2 - lon1) * .pi / 180
        // wrap to [-pi, pi)
        dl = (dl + .pi).truncatingRemainder(dividingBy: 2 * .pi)
        if dl < 0 { dl += 2 * .pi }
        dl -= .pi
        let pm = (p1 + p2) / 2
        let s = sin(pm)
        let w = 1 - e2 * s * s
        let m = a * (1 - e2) / pow(w, 1.5)
        let n = a / w.squareRoot()
        let dy = (p2 - p1) * m
        let dx = dl * n * cos(pm)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// Earth-centered, earth-fixed coordinates in meters.
    public static func ecef(_ c: Coordinate, withElevation: Bool) -> SIMD3<Double> {
        let p = c.lat * .pi / 180, l = c.lon * .pi / 180
        let h = withElevation ? (c.ele ?? 0) : 0
        let n = a / (1 - e2 * sin(p) * sin(p)).squareRoot()
        return SIMD3((n + h) * cos(p) * cos(l), (n + h) * cos(p) * sin(l), (n * (1 - e2) + h) * sin(p))
    }

    /// Length of a polyline in meters.
    public static func length(_ pts: [Coordinate]) -> Double {
        guard pts.count > 1 else { return 0 }
        var sum = 0.0
        for i in 1..<pts.count { sum += distance(pts[i - 1], pts[i]) }
        return sum
    }

    /// Running distance from the first point, one value per point.
    public static func cumulative(_ pts: [Coordinate]) -> [Double] {
        var out = [Double](repeating: 0, count: pts.count)
        for i in pts.indices.dropFirst() { out[i] = out[i - 1] + distance(pts[i - 1], pts[i]) }
        return out
    }

    /// Ascent and descent in meters with a hysteresis threshold, the same
    /// method as the prototype (5 m).
    public static func ascentDescent(_ pts: [Coordinate], threshold: Double = 5) -> (up: Double, down: Double) {
        let zs = pts.compactMap(\.ele)
        guard zs.count == pts.count, var ref = zs.first else { return (0, 0) }
        var up = 0.0, down = 0.0
        for z in zs.dropFirst() {
            if z - ref >= threshold { up += z - ref; ref = z }
            else if ref - z >= threshold { down += ref - z; ref = z }
        }
        return (up, down)
    }

    /// Douglas–Peucker importance per vertex (SPEC.md 8.1): keeping the vertices
    /// with `importance > tolerance` gives classic Douglas–Peucker with that
    /// tolerance, and larger tolerances give nested subsets. End points get
    /// `.infinity`. With `maxChord`, chords longer than that are always split.
    public static func importance(_ pts: [Coordinate], withElevation: Bool = false,
                                  maxChord: Double? = nil) -> [Double] {
        let n = pts.count
        guard n > 2 else { return [Double](repeating: .infinity, count: n) }
        let xyz = pts.map { ecef($0, withElevation: withElevation) }
        var imp = [Double](repeating: 0, count: n)
        imp[0] = .infinity
        imp[n - 1] = .infinity
        var stack: [(Int, Int, Double)] = [(0, n - 1, .infinity)]
        while let top = stack.popLast() {
            let (i, j, cap) = top
            if j - i < 2 { continue }
            let a = xyz[i], b = xyz[j]
            let d = b - a
            let l2 = (d * d).sum()
            var best = -1.0, bk = i + 1
            for k in (i + 1)..<j {
                let p = xyz[k]
                var t = l2 == 0 ? 0 : ((p - a) * d).sum() / l2
                t = max(0, min(1, t))
                let q = a + t * d
                let e = p - q
                let dist = (e * e).sum().squareRoot()
                if dist > best { best = dist; bk = k }
            }
            if let mc = maxChord, l2.squareRoot() > mc { best = .infinity }
            let e = min(best, cap)
            imp[bk] = e
            stack.append((i, bk, e))
            stack.append((bk, j, e))
        }
        return imp
    }

    /// Splits segments longer than `maxSegment` meters by inserting points
    /// (SPEC.md section 6: level-0 segments at most 1 km).
    public static func densify(_ pts: [Coordinate], maxSegment: Double = 1000) -> [Coordinate] {
        guard pts.count > 1 else { return pts }
        var out = [pts[0]]
        for i in 1..<pts.count {
            let a = pts[i - 1], b = pts[i]
            let d = distance(a, b)
            if d > maxSegment {
                let k = Int((d / maxSegment).rounded(.up))
                var dlon = b.lon - a.lon
                if dlon >= 180 { dlon -= 360 } else if dlon < -180 { dlon += 360 }
                for s in 1..<k {
                    let t = Double(s) / Double(k)
                    var lon = a.lon + dlon * t
                    if lon >= 180 { lon -= 360 } else if lon < -180 { lon += 360 }
                    let ele: Double? = (a.ele != nil && b.ele != nil) ? a.ele! + (b.ele! - a.ele!) * t : nil
                    out.append(Coordinate(lon: lon, lat: a.lat + (b.lat - a.lat) * t, ele: ele))
                }
            }
            out.append(b)
        }
        return out
    }
}
