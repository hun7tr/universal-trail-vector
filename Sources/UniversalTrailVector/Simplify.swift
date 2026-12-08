import Foundation

/// Douglas–Peucker importance per vertex (SPEC.md 8.1).
///
/// Keeping the vertices with `importance > tolerance` gives the same result as
/// classic Douglas–Peucker with that tolerance. Results for larger tolerances
/// are subsets of results for smaller ones, which makes the levels nested.
/// With `maxChord`, chords longer than `maxChord` are always split.
func douglasPeuckerImportance(_ pts: [SIMD3<Double>], maxChord: Double? = nil) -> [Double] {
    let n = pts.count
    var imp = [Double](repeating: 0, count: n)
    guard n > 0 else { return imp }
    imp[0] = .infinity
    imp[n - 1] = .infinity
    var stack: [(Int, Int, Double)] = [(0, n - 1, .infinity)]
    while let item = stack.popLast() {
        let (i, j, cap) = item
        if j - i < 2 { continue }
        var best = -1.0
        var bk = i + 1
        let a = pts[i], b = pts[j]
        for k in (i + 1) ..< j {
            let d = Geodesy.pointSegment(pts[k], a, b).distance
            if d > best {
                best = d
                bk = k
            }
        }
        if let maxChord, Geodesy.norm(b.x - a.x, b.y - a.y, b.z - a.z) > maxChord {
            best = .infinity
        }
        let e = min(best, cap)
        imp[bk] = e
        stack.append((i, bk, e))
        stack.append((bk, j, e))
    }
    return imp
}
