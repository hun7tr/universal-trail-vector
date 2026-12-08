import Foundation

/// Distances on the WGS 84 ellipsoid (SPEC.md section 6).
///
/// The operations are written in the same order as in the Python prototype so
/// that both produce identical files.
public enum Geodesy {
    static let a = 6_378_137.0
    static let f = 1.0 / 298.257223563
    static let e2 = f * (2.0 - f)
    static let degToRad = Double.pi / 180.0

    @inline(__always) static func norm(_ dx: Double, _ dy: Double, _ dz: Double = 0.0) -> Double {
        (dx * dx + dy * dy + dz * dz).squareRoot()
    }

    /// Normative length of a segment in meters. Inputs in degrees.
    public static func segmentDistance(lon1: Double, lat1: Double, lon2: Double, lat2: Double) -> Double {
        let p1 = lat1 * degToRad
        let p2 = lat2 * degToRad
        var dl = (lon2 - lon1) * degToRad
        if dl >= Double.pi {
            dl -= 2 * Double.pi
        } else if dl < -Double.pi {
            dl += 2 * Double.pi
        }
        let pm = (p1 + p2) / 2
        let s = sin(pm)
        let w = 1 - e2 * s * s
        let m = a * (1 - e2) / (w * w.squareRoot())
        let n = a / w.squareRoot()
        return norm((p2 - p1) * m, dl * n * cos(pm))
    }

    /// Earth-centered, earth-fixed coordinates in meters.
    static func ecef(lon: Double, lat: Double, h: Double = 0.0) -> SIMD3<Double> {
        let p = lat * degToRad
        let l = lon * degToRad
        let sp = sin(p)
        let cp = cos(p)
        let n = a / (1 - e2 * sp * sp).squareRoot()
        return SIMD3((n + h) * cp * cos(l), (n + h) * cp * sin(l), (n * (1 - e2) + h) * sp)
    }

    /// Distance from `p` to the segment `a`–`b` in 3D, and the segment parameter.
    @inline(__always) static func pointSegment(_ p: SIMD3<Double>, _ a: SIMD3<Double>, _ b: SIMD3<Double>)
        -> (distance: Double, t: Double)
    {
        let dx = b.x - a.x, dy = b.y - a.y, dz = b.z - a.z
        let l2 = dx * dx + dy * dy + dz * dz
        let t = l2 == 0 ? 0.0 : max(0.0, min(1.0, ((p.x - a.x) * dx + (p.y - a.y) * dy + (p.z - a.z) * dz) / l2))
        let d = norm(p.x - (a.x + t * dx), p.y - (a.y + t * dy), p.z - (a.z + t * dz))
        return (d, t)
    }

    /// Meters per degree of latitude and longitude at a latitude (local scale).
    static func metersPerDegree(latitude: Double) -> (lat: Double, lon: Double) {
        let p = latitude * degToRad
        let s = sin(p)
        let w = 1 - e2 * s * s
        let m = a * (1 - e2) / (w * w.squareRoot())
        let n = a / w.squareRoot()
        return (m * degToRad, n * cos(p) * degToRad)
    }
}

/// Rounds half up, as the prototype does, so both write identical files.
@inline(__always) func roundHalfUp(_ x: Double) -> Int64 {
    Int64((x + 0.5).rounded(.down))
}
