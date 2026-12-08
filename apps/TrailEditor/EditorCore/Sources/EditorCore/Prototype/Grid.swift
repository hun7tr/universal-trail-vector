import Foundation

/// A vertex on the integer grid (SPEC.md 1.3).
struct GridPoint: Hashable {
    var x: Int
    var y: Int
    var z: Int

    func sameHorizontal(_ o: GridPoint) -> Bool { x == o.x && y == o.y }
}

/// The file's coordinate grid: `10^-p` degrees and `10^-q` meters.
struct Grid {
    let p: Int
    let q: Int
    let hasElevation: Bool
    let cs: Double
    let zs: Double
    let u: Int

    init(p: Int, q: Int, hasElevation: Bool) {
        self.p = p
        self.q = q
        self.hasElevation = hasElevation
        var c = 1
        for _ in 0..<p { c *= 10 }
        cs = Double(c)
        u = 360 * c
        var z = 1
        for _ in 0..<q { z *= 10 }
        zs = Double(z)
    }

    func wrap(_ x: Int) -> Int {
        let h = u / 2
        var v = x
        while v >= h { v -= u }
        while v < -h { v += u }
        return v
    }

    func quantize(_ c: Coordinate) -> GridPoint {
        let x = wrap(Int((c.lon * cs + 0.5).rounded(.down)))
        let y = Int((c.lat * cs + 0.5).rounded(.down))
        let z = hasElevation ? Int(((c.ele ?? 0) * zs + 0.5).rounded(.down)) : 0
        return GridPoint(x: x, y: y, z: z)
    }

    func coordinate(_ g: GridPoint) -> Coordinate {
        Coordinate(lon: Double(g.x) / cs, lat: Double(g.y) / cs, ele: hasElevation ? Double(g.z) / zs : nil)
    }

    /// Snaps a coordinate to the grid, keeping it as a coordinate.
    func snap(_ c: Coordinate) -> Coordinate { coordinate(quantize(c)) }

    func distance(_ a: GridPoint, _ b: GridPoint) -> Double {
        Geodesy.distance(lon1: Double(a.x) / cs, lat1: Double(a.y) / cs, lon2: Double(b.x) / cs, lat2: Double(b.y) / cs)
    }
}

struct GridBox {
    var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min

    init() {}

    init<S: Sequence>(_ pts: S) where S.Element == GridPoint {
        for p in pts { add(p) }
    }

    mutating func add(_ p: GridPoint) {
        minX = min(minX, p.x)
        minY = min(minY, p.y)
        maxX = max(maxX, p.x)
        maxY = max(maxY, p.y)
    }

    func write(to w: inout ByteWriter) {
        w.i32(Int32(minX))
        w.i32(Int32(minY))
        w.i32(Int32(maxX))
        w.i32(Int32(maxY))
    }
}
