import Foundation

/// Connects lines that touch, cross or run along each other, for the GPX import.
///
/// GPX has no junctions. A side trail or an alternate is a track of its own
/// that starts next to another track, crosses it, or follows it for a while.
/// `LineJoiner` finds these places within `tolerance` meters and cuts the
/// lines there so that they share a node, in three steps:
///
/// 1. Shared stretches. Where a line runs along an earlier line, or along an
///    earlier part of itself, for at least `minShared` meters (`minSelfShared`
///    for itself), its own copy is dropped: the line uses the earlier
///    geometry there, and both are cut where they come together and where
///    they part. A line that comes back the way it went gets a node at the
///    turning point, so an out-and-back side trip becomes a spur.
/// 2. Line ends. A line end within the tolerance of another line, or of a
///    distant part of its own line, moves onto it, to an end or cut of that
///    line within the tolerance if there is one, else to a new cut.
/// 3. Crossings. Lines that cross get a common node, unless one runs along
///    the other on both sides of the crossing (two noisy recordings of one
///    trail cross each other many times).
///
/// New cuts closer than `mergeRadius` to a vertex use the vertex, so that no
/// tiny edges appear. `pieces(of:)` and `path(of:pieces:)` give the result.
struct LineJoiner {
    typealias Point = TrailNetwork.Point
    typealias Scale = (lat: Double, lon: Double)

    /// Where a line is cut: at fraction `t` of the segment from vertex
    /// `segment` to the next (0 ≤ t < 1; 0 is the vertex itself). The node is
    /// `point`, which can lie up to the tolerance away from the line.
    struct Cut {
        var segment: Int
        var t: Double
        var point: Point
        /// Distance from the start of the line, meters.
        var along: Double
    }

    /// A stretch of a line that uses the geometry of another line.
    struct Shared {
        /// The line whose geometry the stretch uses (possibly the line itself).
        var target: Int
        /// Where the stretch starts and ends along the target, meters;
        /// `from > to` where it runs against the target's direction.
        var from: Double
        var to: Double
        /// The part of this line that is dropped, meters along it.
        var start: Double
        var end: Double
    }

    /// A part of a line between two cuts.
    struct Piece {
        var points: [Point]
        /// Meters along the line.
        var start: Double
        var end: Double
    }

    /// One step of a line through the network: a piece of its own, or a
    /// stretch of another line.
    enum Step {
        case piece(Int)
        case shared(Shared)
    }

    struct Statistics {
        var movedEnds = 0
        var sharedStretches = 0
        var turnarounds = 0
        var sharedMeters = 0.0
        var crossings = 0
    }

    private struct Hit {
        var line: Int
        var segment: Int
        var t: Double
        var distance: Double
        var along: Double
    }

    private struct Run {
        var line: Int
        var first: Int
        var start: Hit
        var last: Int
        var end: Hit
    }

    let tolerance: Double
    /// New cuts closer than this to a vertex use the vertex.
    let mergeRadius: Double
    /// Parts of one line closer than this along the line never join.
    let ownGap: Double
    /// The shortest stretch along another line that counts as shared.
    let minShared: Double
    /// The shortest stretch along the line itself that counts as shared.
    let minSelfShared: Double
    /// A shared stretch starts and ends within the tolerance but may stray
    /// this far in between.
    let looseTolerance: Double
    /// Parts of a shared stretch farther away than that are bridged if
    /// shorter than this.
    let bridge: Double
    var findsSharedStretches = true
    var findsCrossings = true

    private(set) var lines: [[Point]]
    private(set) var cuts: [[Cut]]
    private(set) var shared: [[Shared]]
    private(set) var statistics = Statistics()
    private var dropped: [[Bool]]
    private var along: [[Double]]
    private var grid: SegmentGrid

    /// `lines` must each have at least two points, without consecutive
    /// duplicates, at valid positions. `gridMeters` is the size of one grid step.
    init(lines: [[Point]], tolerance: Double, gridMeters: Double) {
        self.tolerance = tolerance
        mergeRadius = max(1.0, 2 * gridMeters)
        ownGap = max(4 * tolerance, 20.0)
        minShared = max(5 * tolerance, 50.0)
        minSelfShared = max(10 * tolerance, 100.0)
        looseTolerance = 1.5 * tolerance
        bridge = max(3 * tolerance, 30.0)
        self.lines = lines
        cuts = Array(repeating: [], count: lines.count)
        shared = Array(repeating: [], count: lines.count)
        dropped = lines.map { Array(repeating: false, count: max($0.count - 1, 0)) }
        along = lines.map { line in
            var c = [0.0]
            c.reserveCapacity(line.count)
            for k in 1 ..< line.count {
                c.append(c[k - 1] + Geodesy.segmentDistance(lon1: line[k - 1].longitude, lat1: line[k - 1].latitude,
                                                            lon2: line[k].longitude, lat2: line[k].latitude))
            }
            return c
        }
        grid = SegmentGrid(cellDegrees: max(0.005, 2 * tolerance / 111_000))
        for (li, line) in lines.enumerated() {
            for s in 0 ..< line.count - 1 {
                grid.insert(li, s, line[s], line[s + 1])
            }
        }
    }

    /// Finds shared stretches, joins line ends and splits crossings.
    mutating func run() {
        if findsSharedStretches { findSharedStretches() }
        joinEnds()
        if findsCrossings { findCrossings() }
    }

    /// Line `l` cut into pieces at its cuts, in order along the line. Two
    /// cuts at one vertex with different nodes give a piece between them.
    func pieces(of l: Int) -> [Piece] {
        let line = lines[l]
        let sorted = cuts[l].sorted { ($0.segment, $0.t) < ($1.segment, $1.t) }
        var result: [Piece] = []
        var current: [Point] = [line[0]]
        var start = 0.0
        var c = 0
        for s in 0 ..< line.count - 1 {
            while c < sorted.count, sorted[c].segment == s {
                let cut = sorted[c]
                c += 1
                if cut.t == 0 {
                    // The cut is at vertex s, the last point so far; its node replaces it.
                    if current.count == 1 {
                        if Self.same(current[0], cut.point) { continue }
                        current.append(cut.point)
                    } else {
                        current[current.count - 1] = cut.point
                    }
                } else {
                    current.append(cut.point)
                }
                result.append(Piece(points: current, start: start, end: cut.along))
                current = [cut.point]
                start = cut.along
            }
            current.append(line[s + 1])
        }
        result.append(Piece(points: current, start: start, end: length(l)))
        return result
    }

    /// The steps of line `l`, given its pieces: own pieces by index, and a
    /// shared stretch in place of the pieces it drops.
    func path(of l: Int, pieces: [Piece]) -> [Step] {
        var steps: [Step] = []
        var used = Set<Int>()
        for (k, piece) in pieces.enumerated() {
            var stretch: Int?
            if piece.end > piece.start {
                stretch = shared[l].firstIndex { piece.start >= $0.start - 1e-9 && piece.end <= $0.end + 1e-9 }
            }
            if let m = stretch {
                if used.insert(m).inserted { steps.append(.shared(shared[l][m])) }
            } else {
                steps.append(.piece(k))
            }
        }
        return steps
    }

    // MARK: Geometry

    static func wrap(_ dLon: Double) -> Double {
        if dLon >= 180 { return dLon - 360 }
        if dLon < -180 { return dLon + 360 }
        return dLon
    }

    static func same(_ a: Point, _ b: Point) -> Bool {
        a.longitude == b.longitude && a.latitude == b.latitude
    }

    private static func offset(_ p: Point, from o: Point, _ scale: Scale) -> (x: Double, y: Double) {
        (wrap(p.longitude - o.longitude) * scale.lon, (p.latitude - o.latitude) * scale.lat)
    }

    private static func distance(_ p: Point, _ q: Point, _ scale: Scale) -> Double {
        let o = offset(q, from: p, scale)
        return (o.x * o.x + o.y * o.y).squareRoot()
    }

    /// The distance from p to segment a–b and the fraction of its nearest point.
    private static func project(_ p: Point, _ a: Point, _ b: Point, _ scale: Scale) -> (distance: Double, t: Double) {
        let oa = offset(a, from: p, scale), ob = offset(b, from: p, scale)
        let dx = ob.x - oa.x, dy = ob.y - oa.y
        let len2 = dx * dx + dy * dy
        let t = len2 > 0 ? min(max(-(oa.x * dx + oa.y * dy) / len2, 0), 1) : 0
        let qx = oa.x + t * dx, qy = oa.y + t * dy
        return ((qx * qx + qy * qy).squareRoot(), t)
    }

    private static func interpolate(_ a: Point, _ b: Point, _ t: Double) -> Point {
        var lon = a.longitude + t * wrap(b.longitude - a.longitude)
        if lon > 180 { lon -= 360 } else if lon < -180 { lon += 360 }
        var elevation: Double?
        if let ea = a.elevation, let eb = b.elevation {
            elevation = ea + t * (eb - ea)
        } else {
            elevation = a.elevation ?? b.elevation
        }
        return (longitude: lon, latitude: a.latitude + t * (b.latitude - a.latitude), elevation: elevation)
    }

    private func length(_ l: Int) -> Double { along[l][along[l].count - 1] }

    private func position(_ l: Int, _ s: Int, _ t: Double) -> Double {
        along[l][s] + t * (along[l][s + 1] - along[l][s])
    }

    /// The point `a` meters along line `l`.
    private func point(_ l: Int, at a: Double) -> Point {
        let al = along[l]
        let a = min(max(a, 0), al[al.count - 1])
        var lo = 0, hi = al.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if al[mid] <= a { lo = mid } else { hi = mid }
        }
        let span = al[hi] - al[lo]
        return Self.interpolate(lines[l][lo], lines[l][hi], span > 0 ? (a - al[lo]) / span : 0)
    }

    /// The segments of line `l` that overlap the part from `a0` to `a1` meters along it.
    private func segments(of l: Int, from a0: Double, to a1: Double) -> Range<Int> {
        let al = along[l]
        var lo = 0, hi = al.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if al[mid] <= a0 { lo = mid + 1 } else { hi = mid }
        }
        let first = min(max(lo - 1, 0), al.count - 2)
        lo = 0
        hi = al.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if al[mid] < a1 { lo = mid + 1 } else { hi = mid }
        }
        return first ..< max(min(lo, al.count - 1), first + 1)
    }

    /// Segments of all lines whose grid cells overlap the box, sorted by line and segment.
    private func segments(west: Double, width: Double, south: Double, north: Double) -> [Int64] {
        if let refs = grid.candidates(west: west, width: width, south: south, north: north) { return refs }
        var all: [Int64] = []
        for (l, line) in lines.enumerated() {
            for s in 0 ..< line.count - 1 { all.append(SegmentGrid.ref(l, s)) }
        }
        return all
    }

    private func segments(near p: Point, radius: Double) -> (refs: [Int64], scale: Scale) {
        let scale = Geodesy.metersPerDegree(latitude: p.latitude)
        let rLat = radius / scale.lat, rLon = radius / max(scale.lon, 1e-3)
        let refs = segments(west: p.longitude - rLon, width: 2 * rLon, south: p.latitude - rLat, north: p.latitude + rLat)
        return (refs, scale)
    }

    // MARK: Nodes

    /// The ends and cuts of line `l`.
    private func nodes(_ l: Int) -> [(point: Point, along: Double)] {
        var out: [(point: Point, along: Double)] = [(lines[l][0], 0), (lines[l][lines[l].count - 1], length(l))]
        for c in cuts[l] { out.append((c.point, c.along)) }
        return out
    }

    /// Whether no shared stretch of line `l` lies between `a` and `b` meters along it.
    private func clear(_ l: Int, _ a: Double, _ b: Double) -> Bool {
        let lo = min(a, b), hi = max(a, b)
        return !shared[l].contains { max($0.start, lo) < min($0.end, hi) - 1e-9 }
    }

    private mutating func moveEnd(_ l: Int, atEnd: Bool, to q: Point) {
        let k = atEnd ? lines[l].count - 1 : 0
        lines[l][k] = q
        let s = atEnd ? k - 1 : 0
        grid.insert(l, s, lines[l][s], lines[l][s + 1])
    }

    /// Moves every node at `old`, cuts and line ends, to `new`.
    private mutating func replace(_ old: Point, with new: Point) {
        for l in lines.indices {
            for c in cuts[l].indices where Self.same(cuts[l][c].point, old) {
                cuts[l][c].point = new
            }
            if Self.same(lines[l][0], old) { moveEnd(l, atEnd: false, to: new) }
            if Self.same(lines[l][lines[l].count - 1], old) { moveEnd(l, atEnd: true, to: new) }
        }
    }

    private mutating func addCut(_ l: Int, _ cut: Cut) {
        if cuts[l].contains(where: { $0.segment == cut.segment && $0.t == cut.t && Self.same($0.point, cut.point) }) {
            return
        }
        cuts[l].append(cut)
    }

    /// Makes vertex `k` of line `l` a node at `q`.
    private mutating func setVertex(_ l: Int, _ k: Int, to q: Point) {
        let n = lines[l].count
        if k == 0 || k == n - 1 {
            moveEnd(l, atEnd: k == n - 1, to: q)
        } else {
            addCut(l, Cut(segment: k, t: 0, point: q, along: along[l][k]))
        }
    }

    /// A node of line `l` for the position (segment `s`, fraction `t`) next
    /// to `p`: the end or cut of `l` within the tolerance of `p` that is
    /// nearest along the line and that `accept` allows, else a vertex within
    /// the merge radius, else a new cut. Returns the node and its distance along `l`.
    private mutating func attach(_ l: Int, _ s: Int, _ t: Double, near p: Point, _ scale: Scale,
                                 accept: (Point, Double) -> Bool = { _, _ in true }) -> (point: Point, along: Double)
    {
        let here = position(l, s, t)
        var best: (point: Point, along: Double)?
        var gap = Double.infinity
        for node in nodes(l) where Self.distance(p, node.point, scale) <= tolerance && abs(node.along - here) < gap {
            guard clear(l, node.along, here), accept(node.point, node.along) else { continue }
            best = node
            gap = abs(node.along - here)
        }
        if let best { return best }
        let line = lines[l], al = along[l]
        let k = here - al[s] <= al[s + 1] - here ? s : s + 1
        if abs(al[k] - here) <= mergeRadius {
            if k > 0, k < line.count - 1 { addCut(l, Cut(segment: k, t: 0, point: line[k], along: al[k])) }
            return (line[k], al[k])
        }
        let q = Self.interpolate(line[s], line[s + 1], t)
        addCut(l, Cut(segment: s, t: t, point: q, along: here))
        return (q, here)
    }

    // MARK: 1. Shared stretches

    private mutating func findSharedStretches() {
        for j in lines.indices {
            let line = lines[j], aj = along[j]
            var hits: [[Int: [Hit]]] = []
            hits.reserveCapacity(line.count)
            for (k, p) in line.enumerated() {
                let (refs, scale) = segments(near: p, radius: looseTolerance)
                var byLine: [Int: [Hit]] = [:]
                for ref in refs {
                    let i = SegmentGrid.line(ref), s = SegmentGrid.segment(ref)
                    if i > j || dropped[i][s] { continue }
                    // Of its own line, only parts well behind this point.
                    if i == j, aj[s + 1] > aj[k] - ownGap { continue }
                    let (d, t) = Self.project(p, lines[i][s], lines[i][s + 1], scale)
                    if d <= looseTolerance {
                        byLine[i, default: []].append(Hit(line: i, segment: s, t: t, distance: d, along: position(i, s, t)))
                    }
                }
                hits.append(byLine)
            }
            findRuns(j, hits)
        }
    }

    /// Finds the stretches where line `j` follows another line, in order, and drops them.
    private mutating func findRuns(_ j: Int, _ hits: [[Int: [Hit]]]) {
        let n = lines[j].count, aj = along[j]
        var k = 0
        var exclude: Int?
        while k < n {
            var best: Run?
            var bestLength = -1.0
            for i in hits[k].keys.sorted() where i != exclude {
                let starts = (hits[k][i] ?? []).filter { !dropped[i][$0.segment] && $0.distance <= tolerance }
                guard let h0 = starts.min(by: { $0.distance < $1.distance }) else { continue }
                let run = grow(j, from: k, h0, hits)
                let lengthHere = aj[run.last] - aj[run.first]
                let lengthThere = abs(run.end.along - run.start.along)
                if i == j, max(run.start.along, run.end.along) > aj[k] { continue }
                let need = i == j ? minSelfShared : minShared
                if lengthHere >= need, lengthThere >= need, lengthHere > bestLength {
                    best = run
                    bestLength = lengthHere
                }
            }
            exclude = nil
            guard let run = best else {
                k += 1
                continue
            }
            apply(j, run)
            if run.last >= n - 1 { break }
            // Another stretch, along another line, may start where this one ends.
            k = run.last
            exclude = run.line
        }
    }

    /// Follows line `h0.line` from vertex `ks` of line `j` as far as `j` stays near it.
    private func grow(_ j: Int, from ks: Int, _ h0: Hit, _ hits: [[Int: [Hit]]]) -> Run {
        let n = lines[j].count, aj = along[j], i = h0.line
        var lastK = ks, last = h0
        var goodK = ks, good = h0
        var direction = 0.0
        var k = ks + 1
        while k < n {
            let gap = aj[k] - aj[lastK]
            if k > lastK + 1, gap > bridge { break }
            var best: Hit?
            var score = Double.infinity
            for h in hits[k][i] ?? [] where !dropped[i][h.segment] {
                guard follows(j, i, from: lastK, last, to: k, h, direction: direction) else { continue }
                let sc = abs(abs(h.along - last.along) - gap)
                if sc < score {
                    best = h
                    score = sc
                }
            }
            if let best {
                lastK = k
                last = best
                if best.distance <= tolerance {
                    goodK = k
                    good = best
                }
                if direction == 0, abs(best.along - h0.along) > 2 * tolerance {
                    direction = best.along > h0.along ? 1 : -1
                }
            }
            k += 1
        }
        return Run(line: i, first: ks, start: h0, last: goodK, end: good)
    }

    /// Whether line `j` from vertex `k0` (next to `h0` on line `i`) to vertex
    /// `k1` can follow line `i` to `h1`.
    private func follows(_ j: Int, _ i: Int, from k0: Int, _ h0: Hit, to k1: Int, _ h1: Hit, direction: Double) -> Bool {
        let gap = along[j][k1] - along[j][k0]
        let da = h1.along - h0.along
        if abs(da) > gap + 2 * tolerance { return false }
        if direction != 0, da * direction < -tolerance { return false }
        if !clear(i, h0.along, h1.along) { return false }
        if k1 == k0 + 1, h0.segment != h1.segment {
            // The vertices of line i in between must lie along j's segment.
            let a = lines[j][k0], b = lines[j][k1]
            let scale = Geodesy.metersPerDegree(latitude: a.latitude)
            for v in min(h0.segment, h1.segment) + 1 ... max(h0.segment, h1.segment)
                where Self.project(lines[i][v], a, b, scale).distance > looseTolerance
            {
                return false
            }
        }
        return true
    }

    private mutating func apply(_ j: Int, _ run: Run) {
        let i = run.line, ks = run.first, ke = run.last
        let aj = along[j]
        let mergeRadius = self.mergeRadius
        let turn = run.start.segment + 1
        if i == j, run.start.along > run.end.along, aj[ks] - run.start.along <= 2 * ownGap, turn < ks {
            // The line turns around and comes back the way it went: the
            // turning point becomes a node, the way back uses the way there.
            let middle = (run.start.along + aj[ks]) / 2
            var m = turn
            for v in turn ..< ks where abs(aj[v] - middle) < abs(aj[m] - middle) {
                m = v
            }
            setVertex(j, m, to: lines[j][m])
            let p1 = lines[j][ke], limit = aj[m] - mergeRadius
            let (q1, a1) = attach(i, run.end.segment, run.end.t, near: p1, Geodesy.metersPerDegree(latitude: p1.latitude)) {
                $1 < limit
            }
            setVertex(j, ke, to: q1)
            drop(j, from: m, to: ke, Shared(target: j, from: aj[m], to: a1, start: aj[m], end: aj[ke]))
            statistics.turnarounds += 1
            return
        }
        let p0 = lines[j][ks], p1 = lines[j][ke]
        // Of its own line, only nodes behind the stretch.
        let limit = i == j ? aj[ks] - mergeRadius : Double.infinity
        let (q0, a0) = attach(i, run.start.segment, run.start.t, near: p0, Geodesy.metersPerDegree(latitude: p0.latitude)) {
            $1 < limit
        }
        let (q1, a1) = attach(i, run.end.segment, run.end.t, near: p1, Geodesy.metersPerDegree(latitude: p1.latitude)) {
            $1 < limit
        }
        guard abs(a1 - a0) >= mergeRadius else { return }
        setVertex(j, ks, to: q0)
        setVertex(j, ke, to: q1)
        drop(j, from: ks, to: ke, Shared(target: i, from: a0, to: a1, start: aj[ks], end: aj[ke]))
        statistics.sharedStretches += 1
    }

    private mutating func drop(_ j: Int, from first: Int, to last: Int, _ stretch: Shared) {
        for s in first ..< last { dropped[j][s] = true }
        shared[j].append(stretch)
        statistics.sharedMeters += stretch.end - stretch.start
    }

    // MARK: 2. Line ends

    private mutating func joinEnds() {
        for li in lines.indices {
            for atEnd in [false, true] {
                let n = lines[li].count
                // An end on a shared stretch is already on the other line.
                if dropped[li][atEnd ? n - 2 : 0] { continue }
                joinEnd(li, atEnd: atEnd)
            }
        }
    }

    private mutating func joinEnd(_ li: Int, atEnd: Bool) {
        let n = lines[li].count
        let p = lines[li][atEnd ? n - 1 : 0]
        let otherEnd = lines[li][atEnd ? 0 : n - 1]
        let length = self.length(li)
        let tolerance = self.tolerance, ownGap = self.ownGap, mergeRadius = self.mergeRadius
        let here = atEnd ? length : 0.0
        let (refs, scale) = segments(near: p, radius: tolerance)

        /// A short line must not end up with both ends on one node.
        func collapses(_ q: Point) -> Bool {
            length < ownGap && Self.distance(otherEnd, q, scale) <= mergeRadius
        }

        // The nearest point of any line. Ends of other lines are only targets
        // as part of their line, so that two ends next to a trail both join
        // the trail rather than each other.
        var hit: (line: Int, segment: Int, t: Double, distance: Double)?
        for ref in refs {
            let lj = SegmentGrid.line(ref), s = SegmentGrid.segment(ref)
            if dropped[lj][s] { continue }
            if lj == li {
                // Of its own line, only parts at least `ownGap` away along the line.
                let al = along[li]
                if atEnd ? al[s + 1] > length - ownGap : al[s] < ownGap { continue }
            }
            let (d, t) = Self.project(p, lines[lj][s], lines[lj][s + 1], scale)
            if d <= tolerance, d < (hit?.distance ?? .infinity) { hit = (lj, s, t, d) }
        }
        guard let hit else { return }
        let own = hit.line == li
        let (target, _) = attach(hit.line, hit.segment, hit.t, near: p, scale) { q, a in
            if own, abs(a - here) < ownGap || Self.same(q, p) || (length < ownGap && (a == 0 || a == length)) {
                return false
            }
            return !collapses(q)
        }
        guard !collapses(target) else { return }
        if !Self.same(target, p) {
            statistics.movedEnds += 1
            // Lines that already use this end as a node move with it.
            replace(p, with: target)
        }
        moveEnd(li, atEnd: atEnd, to: target)
    }

    // MARK: 3. Crossings

    private mutating func findCrossings() {
        var found: [(la: Int, s: Int, ta: Double, lb: Int, u: Int, tb: Double)] = []
        for la in lines.indices {
            for s in 0 ..< lines[la].count - 1 where !dropped[la][s] {
                let a = lines[la][s], b = lines[la][s + 1]
                let box = SegmentGrid.box(a, b)
                let scale = Geodesy.metersPerDegree(latitude: a.latitude)
                let pb = Self.offset(b, from: a, scale)
                for ref in segments(west: box.west, width: box.width, south: box.south, north: box.north) {
                    let lb = SegmentGrid.line(ref), u = SegmentGrid.segment(ref)
                    if (lb, u) <= (la, s) || dropped[lb][u] { continue }
                    if lb == la, u < s + 2 || along[la][u] - along[la][s + 1] < ownGap { continue }
                    let c = Self.offset(lines[lb][u], from: a, scale), e = Self.offset(lines[lb][u + 1], from: a, scale)
                    let dx = e.x - c.x, dy = e.y - c.y
                    let den = pb.x * dy - pb.y * dx
                    if den == 0 { continue }
                    let ta = (c.x * dy - c.y * dx) / den
                    let tb = (c.x * pb.y - c.y * pb.x) / den
                    if ta >= 0, ta <= 1, tb >= 0, tb <= 1 { found.append((la, s, ta, lb, u, tb)) }
                }
            }
        }
        found.sort { ($0.la, $0.s, $0.ta, $0.lb, $0.u, $0.tb) < ($1.la, $1.s, $1.ta, $1.lb, $1.u, $1.tb) }
        for f in found {
            cross(f.la, f.s, f.ta, f.lb, f.u, f.tb)
        }
    }

    /// Nodes of line `l` within `radius` of `x`, near `a` meters along the line.
    private func nodes(_ l: Int, near x: Point, at a: Double, within radius: Double, _ scale: Scale) -> [Point] {
        let span = max(radius, ownGap / 2)
        return nodes(l).filter {
            Self.distance(x, $0.point, scale) <= radius && abs($0.along - a) <= span && clear(l, $0.along, a)
        }.map { $0.point }
    }

    /// The distance from `p` to line `o` between `lo` and `hi` meters along
    /// it, leaving out segments that overlap `skip`.
    private func distance(_ p: Point, toLine o: Int, from lo: Double, to hi: Double,
                          skipping skip: ClosedRange<Double>?, _ scale: Scale) -> Double
    {
        let al = along[o]
        var best = Double.infinity
        for s in segments(of: o, from: lo, to: hi) {
            if let skip, max(al[s], skip.lowerBound) < min(al[s + 1], skip.upperBound) { continue }
            best = min(best, Self.project(p, lines[o][s], lines[o][s + 1], scale).distance)
        }
        return best
    }

    /// False if one line runs along the other on both sides of the crossing.
    private func transversal(_ la: Int, _ aa: Double, _ lb: Int, _ ab: Double, _ scale: Scale) -> Bool {
        let d = ownGap
        for (l, a, o, oa) in [(la, aa, lb, ab), (lb, ab, la, aa)] {
            var close = 0
            for sign in [-1.0, 1.0] {
                let ta = min(max(a + sign * d, 0), length(l))
                let skip: ClosedRange<Double>? = l == o ? (ta - d / 2) ... (ta + d / 2) : nil
                if distance(point(l, at: ta), toLine: o, from: oa - 2 * d, to: oa + 2 * d, skipping: skip, scale) <= tolerance {
                    close += 1
                }
            }
            if close == 2 { return false }
        }
        return true
    }

    private mutating func cut(_ l: Int, _ s: Int, _ t: Double, at a: Double, node q: Point) {
        let al = along[l], n = lines[l].count
        let k = a - al[s] <= al[s + 1] - a ? s : s + 1
        if abs(al[k] - a) <= mergeRadius {
            // Crossings near line ends are left to the ends, so k is inside the line.
            if k > 0, k < n - 1 { addCut(l, Cut(segment: k, t: 0, point: q, along: al[k])) }
        } else {
            addCut(l, Cut(segment: s, t: t, point: q, along: a))
        }
    }

    private mutating func cross(_ la: Int, _ s: Int, _ ta: Double, _ lb: Int, _ u: Int, _ tb: Double) {
        var x = Self.interpolate(lines[la][s], lines[la][s + 1], ta)
        let xb = Self.interpolate(lines[lb][u], lines[lb][u + 1], tb)
        if let za = x.elevation, let zb = xb.elevation { x.elevation = (za + zb) / 2 }
        let aa = position(la, s, ta), ab = position(lb, u, tb)
        guard min(aa, length(la) - aa, ab, length(lb) - ab) >= max(tolerance, mergeRadius) else { return }
        let scale = Geodesy.metersPerDegree(latitude: x.latitude)
        // A node both lines already share nearby: the junction is known.
        let knownB = nodes(lb, near: x, at: ab, within: ownGap, scale)
        if nodes(la, near: x, at: aa, within: ownGap, scale).contains(where: { q in knownB.contains { Self.same($0, q) } }) {
            return
        }
        guard transversal(la, aa, lb, ab, scale) else { return }
        // The common node: an end or cut of either line nearby, else a
        // vertex within the merge radius, else the crossing point.
        var candidates: [(distance: Double, point: Point)] = (nodes(la, near: x, at: aa, within: tolerance, scale)
            + nodes(lb, near: x, at: ab, within: tolerance, scale)).map { (distance: Self.distance(x, $0, scale), point: $0) }
        if candidates.isEmpty {
            for (l, sg, a) in [(la, s, aa), (lb, u, ab)] {
                let al = along[l]
                let k = a - al[sg] <= al[sg + 1] - a ? sg : sg + 1
                if abs(al[k] - a) <= mergeRadius {
                    candidates.append((distance: Self.distance(x, lines[l][k], scale), point: lines[l][k]))
                }
            }
        }
        let q = candidates.min { $0.distance < $1.distance }?.point ?? x
        cut(la, s, ta, at: aa, node: q)
        cut(lb, u, tb, at: ab, node: q)
        statistics.crossings += 1
    }
}

/// The segments of all lines by grid cell, to find those near a place quickly.
private struct SegmentGrid {
    typealias Point = TrailNetwork.Point

    let cell: Double
    let columns: Int
    private var cells: [Int64: [Int64]] = [:]
    /// Segments that span too many cells; they are always candidates.
    private var big: [Int64] = []

    init(cellDegrees: Double) {
        cell = cellDegrees
        columns = max(1, Int((360 / cellDegrees).rounded()))
    }

    static func ref(_ line: Int, _ segment: Int) -> Int64 { Int64(line) << 32 | Int64(segment) }
    static func line(_ ref: Int64) -> Int { Int(ref >> 32) }
    static func segment(_ ref: Int64) -> Int { Int(ref & 0xFFFF_FFFF) }

    /// The box of segment a–b; it crosses the antimeridian where that is shorter.
    static func box(_ a: Point, _ b: Point) -> (west: Double, width: Double, south: Double, north: Double) {
        let d = LineJoiner.wrap(b.longitude - a.longitude)
        return (d >= 0 ? a.longitude : a.longitude + d, abs(d), min(a.latitude, b.latitude), max(a.latitude, b.latitude))
    }

    private func cellRange(west: Double, width: Double, south: Double, north: Double) -> (x: ClosedRange<Int>, y: ClosedRange<Int>) {
        let x0 = Int(((west + 180) / cell).rounded(.down)), x1 = Int(((west + width + 180) / cell).rounded(.down))
        let y0 = Int(((south + 90) / cell).rounded(.down)), y1 = Int(((north + 90) / cell).rounded(.down))
        return (x0 ... max(x0, x1), y0 ... max(y0, y1))
    }

    private func key(_ x: Int, _ y: Int) -> Int64 {
        Int64(((x % columns) + columns) % columns) << 32 | Int64(UInt32(truncatingIfNeeded: y))
    }

    mutating func insert(_ line: Int, _ segment: Int, _ a: Point, _ b: Point) {
        let box = Self.box(a, b)
        let r = cellRange(west: box.west, width: box.width, south: box.south, north: box.north)
        let ref = Self.ref(line, segment)
        guard r.x.count * r.y.count <= 256 else {
            big.append(ref)
            return
        }
        for x in r.x {
            for y in r.y { cells[key(x, y), default: []].append(ref) }
        }
    }

    /// The segments in the cells that overlap the box, sorted, each once; nil
    /// if the box covers too many cells.
    func candidates(west: Double, width: Double, south: Double, north: Double) -> [Int64]? {
        let r = cellRange(west: west, width: width, south: south, north: north)
        guard r.x.count <= 4096, r.y.count <= 4096, r.x.count * r.y.count <= 4096 else { return nil }
        var out = big
        for x in r.x {
            for y in r.y {
                if let refs = cells[key(x, y)] { out += refs }
            }
        }
        out.sort()
        var w = 0
        for i in out.indices where i == 0 || out[i] != out[i - 1] {
            out[w] = out[i]
            w += 1
        }
        out.removeLast(out.count - w)
        return out
    }
}
