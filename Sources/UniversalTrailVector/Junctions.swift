import Foundation

/// Connects lines that touch, for the GPX import.
///
/// GPX has no junctions. A side trail or an alternate is a track of its own
/// whose end lies on, or a few meters from, another track, usually somewhere
/// in its middle. `LineJoiner` moves every line end that comes within
/// `tolerance` meters of another line, or of a distant part of its own line,
/// onto that line and cuts the line there, so that both share a node.
///
/// For each line end, in order (line 0 start, line 0 end, line 1 start, ...):
/// 1. Find the nearest point of any line within the tolerance (its own line
///    only where it is at least `4 × tolerance` away along the line).
/// 2. If an end of that line or an earlier cut on it lies within the
///    tolerance of the line end, the end moves there: ends that meet near a
///    trail share one junction.
/// 3. Otherwise the end moves to that point, which becomes a cut of the line;
///    a vertex within `mergeRadius` is used instead of a new point, so that no
///    tiny edges appear.
/// A line no shorter than its own tolerance never gets both ends on one node.
/// Lines that only cross each other are not cut.
struct LineJoiner {
    typealias Point = TrailNetwork.Point

    /// Where a line is cut: at fraction `t` of the segment from vertex
    /// `segment` to the next (0 ≤ t < 1; 0 is the vertex itself).
    struct Cut {
        var segment: Int
        var t: Double
        var point: Point
        /// Distance from the start of the line, meters.
        var along: Double
    }

    private struct Block {
        var firstSegment: Int
        var endSegment: Int
        var minLon = Double.infinity, maxLon = -Double.infinity
        var minLat = Double.infinity, maxLat = -Double.infinity

        mutating func add(_ p: Point) {
            minLon = min(minLon, p.longitude)
            maxLon = max(maxLon, p.longitude)
            minLat = min(minLat, p.latitude)
            maxLat = max(maxLat, p.latitude)
        }

        mutating func add(_ b: Block) {
            minLon = min(minLon, b.minLon)
            maxLon = max(maxLon, b.maxLon)
            minLat = min(minLat, b.minLat)
            maxLat = max(maxLat, b.maxLat)
        }

        func near(_ p: Point, rLon: Double, rLat: Double) -> Bool {
            guard maxLat >= p.latitude - rLat, minLat <= p.latitude + rLat else { return false }
            // A box that spans the antimeridian is always searched.
            if maxLon - minLon >= 180 { return true }
            return maxLon >= p.longitude - rLon && minLon <= p.longitude + rLon
        }
    }

    static let blockSize = 64

    let tolerance: Double
    /// Cuts and ends closer than this to a vertex or an earlier cut use it instead.
    let mergeRadius: Double
    private(set) var lines: [[Point]]
    private(set) var cuts: [[Cut]]
    /// Line ends that were moved onto another line or line end.
    private(set) var movedEnds = 0
    private var lineBoxes: [Block] = []
    private var blocks: [[Block]] = []
    private var along: [[Double]] = []

    /// `lines` must each have at least two points, without consecutive
    /// duplicates. `gridMeters` is the size of one grid step.
    init(lines: [[Point]], tolerance: Double, gridMeters: Double) {
        self.tolerance = tolerance
        mergeRadius = max(1.0, 2 * gridMeters)
        self.lines = lines
        cuts = Array(repeating: [], count: lines.count)
        for line in lines {
            var all = Block(firstSegment: 0, endSegment: line.count - 1)
            var parts: [Block] = []
            var s = 0
            while s < line.count - 1 {
                var b = Block(firstSegment: s, endSegment: min(s + Self.blockSize, line.count - 1))
                for i in b.firstSegment ... b.endSegment { b.add(line[i]) }
                all.add(b)
                parts.append(b)
                s = b.endSegment
            }
            lineBoxes.append(all)
            blocks.append(parts)
            var c = [0.0]
            c.reserveCapacity(line.count)
            for k in 1 ..< line.count {
                c.append(c[k - 1] + Geodesy.segmentDistance(lon1: line[k - 1].longitude, lat1: line[k - 1].latitude,
                                                            lon2: line[k].longitude, lat2: line[k].latitude))
            }
            along.append(c)
        }
    }

    /// Joins all line ends.
    mutating func run() {
        for li in lines.indices {
            join(line: li, atEnd: false)
            join(line: li, atEnd: true)
        }
    }

    /// Each line cut into pieces at its cuts, in order along the line.
    func pieces() -> [[[Point]]] {
        lines.indices.map { (li: Int) -> [[Point]] in
            let line = lines[li]
            let sorted = cuts[li].sorted { ($0.segment, $0.t) < ($1.segment, $1.t) }
            var result: [[Point]] = []
            var current: [Point] = [line[0]]
            var c = 0
            for s in 0 ..< line.count - 1 {
                while c < sorted.count, sorted[c].segment == s {
                    let cut = sorted[c]
                    if cut.t > 0 { current.append(cut.point) }
                    if current.count >= 2 {
                        result.append(current)
                        current = [current[current.count - 1]]
                    }
                    c += 1
                }
                current.append(line[s + 1])
            }
            result.append(current)
            return result
        }
    }

    // MARK: Joining one end

    private static func offset(_ p: Point, from o: Point, _ scale: (lat: Double, lon: Double)) -> (x: Double, y: Double) {
        var dLon = p.longitude - o.longitude
        if dLon >= 180 { dLon -= 360 } else if dLon < -180 { dLon += 360 }
        return (dLon * scale.lon, (p.latitude - o.latitude) * scale.lat)
    }

    private static func interpolate(_ a: Point, _ b: Point, _ t: Double) -> Point {
        var dLon = b.longitude - a.longitude
        if dLon >= 180 { dLon -= 360 } else if dLon < -180 { dLon += 360 }
        var lon = a.longitude + t * dLon
        if lon > 180 { lon -= 360 } else if lon < -180 { lon += 360 }
        var elevation: Double?
        if let ea = a.elevation, let eb = b.elevation {
            elevation = ea + t * (eb - ea)
        } else {
            elevation = a.elevation ?? b.elevation
        }
        return (longitude: lon, latitude: a.latitude + t * (b.latitude - a.latitude), elevation: elevation)
    }

    private mutating func join(line li: Int, atEnd: Bool) {
        let count = lines[li].count
        let vertex = atEnd ? count - 1 : 0
        let p = lines[li][vertex]
        let otherEnd = lines[li][atEnd ? 0 : count - 1]
        let length = along[li][count - 1]
        let tolerance = self.tolerance, mergeRadius = self.mergeRadius
        // Of its own line, only parts at least this far away along the line count.
        let ownGap = max(4 * tolerance, 20.0)
        let here = atEnd ? length : 0.0
        let scale = Geodesy.metersPerDegree(latitude: p.latitude)
        let rLat = tolerance / scale.lat, rLon = tolerance / max(scale.lon, 1e-3)

        func distance(_ q: Point) -> Double {
            let o = Self.offset(q, from: p, scale)
            return (o.x * o.x + o.y * o.y).squareRoot()
        }
        /// A short line must not end up with both ends on one node.
        func collapses(_ q: Point) -> Bool {
            guard length < ownGap else { return false }
            let o = Self.offset(q, from: otherEnd, scale)
            return (o.x * o.x + o.y * o.y).squareRoot() <= mergeRadius
        }

        // The nearest point of any line, including the ends of lines. Ends of
        // other lines are only targets as part of their line, so that two ends
        // next to a trail both join the trail rather than each other.
        var hit: (line: Int, segment: Int, t: Double, distance: Double)?
        for lj in lines.indices where lineBoxes[lj].near(p, rLon: rLon, rLat: rLat) {
            let line = lines[lj]
            for b in blocks[lj] where b.near(p, rLon: rLon, rLat: rLat) {
                for s in b.firstSegment ..< b.endSegment {
                    if lj == li {
                        let nearHere = atEnd ? along[li][s + 1] > length - ownGap : along[li][s] < ownGap
                        if nearHere { continue }
                    }
                    let a = Self.offset(line[s], from: p, scale), c = Self.offset(line[s + 1], from: p, scale)
                    let dx = c.x - a.x, dy = c.y - a.y
                    let len2 = dx * dx + dy * dy
                    let t = len2 > 0 ? min(max(-(a.x * dx + a.y * dy) / len2, 0), 1) : 0
                    let qx = a.x + t * dx, qy = a.y + t * dy
                    let d = (qx * qx + qy * qy).squareRoot()
                    if d <= tolerance, d < (hit?.distance ?? .infinity) {
                        hit = (lj, s, t, d)
                    }
                }
            }
        }
        guard let hit else { return }

        let lj = hit.line
        let line = lines[lj]
        let lineAlong = along[lj]
        let s = hit.segment
        let position = lineAlong[s] + hit.t * (lineAlong[s + 1] - lineAlong[s])

        // A node already on that line nearby: one of its ends or an earlier cut.
        var nodes: [(point: Point, along: Double)] = []
        for (k, a) in [(0, 0.0), (line.count - 1, lineAlong[line.count - 1])] {
            if lj == li, k == vertex || length < ownGap { continue }
            nodes.append((line[k], a))
        }
        for cut in cuts[lj] where !(lj == li && abs(cut.along - here) < ownGap) {
            nodes.append((cut.point, cut.along))
        }
        var target: Point?
        var gap = Double.infinity
        for node in nodes where distance(node.point) <= tolerance && abs(node.along - position) < gap {
            if collapses(node.point) { continue }
            target = node.point
            gap = abs(node.along - position)
        }

        var newCut: Cut?
        if target == nil {
            // A vertex within the merge radius, or a new point on the segment.
            let k = position - lineAlong[s] <= lineAlong[s + 1] - position ? s : s + 1
            if abs(lineAlong[k] - position) <= mergeRadius {
                if k > 0, k < line.count - 1 { newCut = Cut(segment: k, t: 0, point: line[k], along: lineAlong[k]) }
                target = line[k]
            } else {
                let q = Self.interpolate(line[s], line[s + 1], hit.t)
                newCut = Cut(segment: s, t: hit.t, point: q, along: position)
                target = q
            }
        }
        guard let target, !collapses(target) else { return }
        if let newCut { cuts[lj].append(newCut) }
        if distance(target) > 0 || newCut != nil { movedEnds += 1 }
        lines[li][vertex] = target
        // Keep the search boxes around the moved end.
        blocks[li][atEnd ? blocks[li].count - 1 : 0].add(target)
        lineBoxes[li].add(target)
    }
}
