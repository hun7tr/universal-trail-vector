import Foundation

/// Map layers to write into a `.tvr` file (SPEC.md 1.7).
///
/// Collect sources and layers, then add them to a file with `attach(to:)`.
/// The bytes are the same as those of the Python prototype
/// (`tools/prototype/tvrmap.py`) for the same input.
public struct MapData {
    public struct Source: Hashable {
        public var name: String
        public var license: String
        public var attribution: String
        public var date: String
        public var url: String
        public init(name: String, license: String = "", attribution: String = "", date: String = "", url: String = "") {
            self.name = name
            self.license = license
            self.attribution = attribution
            self.date = date
            self.url = url
        }
    }

    public struct Class: Hashable {
        /// Code from SPEC.md Appendix A.
        public var code: UInt32
        /// The source's name of the class.
        public var name: String
        /// The source's own code.
        public var sourceCode: String
        public init(code: UInt32, name: String = "", sourceCode: String = "") {
            self.code = code
            self.name = name
            self.sourceCode = sourceCode
        }
    }

    /// Level-0 cells of a raster layer on the layer's grid: `columns` x `rows`
    /// cells whose north-west cell is (`column`, `row`). Columns count east
    /// from 180° W, rows south from 90° N.
    public struct Raster {
        public var column: Int
        public var row: Int
        public var columns: Int
        public var rows: Int
        /// Row by row from north to south: elevation in steps of the layer's
        /// unit, or a class index.
        public var values: [Int32]
        public var hasData: [Bool]

        public init(column: Int, row: Int, columns: Int, rows: Int, values: [Int32], hasData: [Bool]) {
            precondition(values.count == columns * rows && hasData.count == values.count)
            self.column = column
            self.row = row
            self.columns = columns
            self.rows = rows
            self.values = values
            self.hasData = hasData
        }
    }

    public struct Feature {
        /// Index into the layer's classes.
        public var classIndex: Int
        public var name: String
        public var attribute: UInt32
        /// Lines; or rings (outer ring first, closing point optional); or one point.
        public var parts: [[(longitude: Double, latitude: Double)]]
        public init(classIndex: Int, name: String = "", attribute: UInt32 = 0,
                    parts: [[(longitude: Double, latitude: Double)]]) {
            self.classIndex = classIndex
            self.name = name
            self.attribute = attribute
            self.parts = parts
        }
    }

    public struct Layer {
        public var name: String
        public var kind: MapLayerKind
        /// Level-0 cells per degree.
        public var grid: Int
        public var source: Int?
        public var classes: [Class]
        /// Elevation layers: the step of the values in millimeters.
        public var valueUnitMM: Int32
        public var levels: Int
        public var raster: Raster?
        public var features: [Feature]
        /// Vector layers: simplification tolerance per level in meters.
        public var tolerances: [Double]
        /// Vector layers: whether a feature is kept at a level above 0.
        public var keep: ((Int, Feature) -> Bool)?
    }

    public var sources: [Source] = []
    public var layers: [Layer] = []
    /// Compress tiles with zlib where that makes them smaller.
    public var compress = true

    public init() {}

    @discardableResult
    public mutating func addSource(_ source: Source) -> Int {
        sources.append(source)
        return sources.count - 1
    }

    /// Adds an elevation or class raster with `levels` levels (level k has
    /// 4^k level-0 cells per side: mean elevation, most frequent class).
    public mutating func addRaster(name: String, kind: MapLayerKind, grid: Int, raster: Raster, source: Int? = nil,
                                   classes: [Class] = [], valueUnitMM: Int32 = 1000, levels: Int = 3) throws {
        guard kind.isRaster else { throw TVRError("layer \(name): \(kind.name) is not a raster kind") }
        try Self.checkGrid(name, grid, levels)
        try checkSource(name, source)
        layers.append(Layer(name: name, kind: kind, grid: grid, source: source, classes: classes,
                            valueUnitMM: kind == .elevation ? valueUnitMM : 0, levels: levels, raster: raster,
                            features: [], tolerances: [], keep: nil))
    }

    /// Adds a line, area or point layer with one level per tolerance (meters).
    public mutating func addVectors(name: String, kind: MapLayerKind, grid: Int, classes: [Class],
                                    features: [Feature], source: Int? = nil, tolerances: [Double] = [1, 10],
                                    keep: ((Int, Feature) -> Bool)? = nil) throws {
        guard !kind.isRaster else { throw TVRError("layer \(name): \(kind.name) is not a vector kind") }
        try Self.checkGrid(name, grid, tolerances.count)
        try checkSource(name, source)
        layers.append(Layer(name: name, kind: kind, grid: grid, source: source, classes: classes, valueUnitMM: 0,
                            levels: tolerances.count, raster: nil, features: features, tolerances: tolerances,
                            keep: keep))
    }

    static func checkGrid(_ name: String, _ grid: Int, _ levels: Int) throws {
        guard (1 ... MapFormat.maxLevels).contains(levels) else {
            throw TVRError("layer \(name): 1 to \(MapFormat.maxLevels) levels")
        }
        guard grid > 0, grid <= MapFormat.maxGrid, grid % (1 << (2 * (levels - 1))) == 0 else {
            throw TVRError("layer \(name): grid \(grid) is not divisible by 4^\(levels - 1)")
        }
    }

    func checkSource(_ name: String, _ source: Int?) throws {
        if let s = source, !sources.indices.contains(s) { throw TVRError("layer \(name): source \(s) out of range") }
    }
}

// MARK: - Sections

extension MapData {
    struct Tile {
        var layer = 0
        var level: Int
        var column: Int
        var row: Int
        var raw: [UInt8]
        var count: Int
        var box: BBox
        var compression = MapFormat.compressionNone
        var offset = 0
        var length = 0
    }

    typealias Section = (type: UInt32, bytes: [UInt8], count: Int)

    /// The map sections for a file with `gridUnits` (10^p) per degree. `sidx`
    /// gives the string index of a string, adding it if needed; it is called
    /// in the same order as in the prototype, so the string tables match.
    func sections(gridUnits cs: Int, sidx: (String) -> Int) throws -> (before: [Section], after: [Section]) {
        var srcs = ByteWriter()
        for s in sources {
            for v in [s.name, s.license, s.attribution, s.date, s.url] { srcs.u32(UInt32(sidx(v))) }
            srcs.u32(0)
        }
        var mcls = ByteWriter()
        var mlay = ByteWriter()
        var tiles: [Tile] = []
        var classCount = 0
        for (li, layer) in layers.enumerated() {
            let firstClass = classCount
            for c in layer.classes {
                mcls.u32(c.code)
                mcls.u32(UInt32(sidx(c.name)))
                mcls.u32(UInt32(sidx(c.sourceCode)))
                mcls.u32(0)
                classCount += 1
            }
            var layerTiles = try layer.kind.isRaster ? rasterTiles(layer, cs: cs)
                : vectorTiles(layer, cs: cs, sidx: sidx)
            for i in layerTiles.indices { layerTiles[i].layer = li }
            let firstTile = tiles.count
            tiles += layerTiles
            mlay.u32(layer.kind.rawValue)
            mlay.u32(UInt32(sidx(layer.name)))
            mlay.u32(layer.source.map { UInt32($0 + 1) } ?? 0)
            mlay.u32(0)
            mlay.u32(UInt32(firstClass))
            mlay.u32(UInt32(layer.classes.count))
            mlay.u32(UInt32(layer.grid))
            mlay.u32(UInt32(layer.levels))
            mlay.u32(UInt32(firstTile))
            mlay.u32(UInt32(layerTiles.count))
            mlay.i32(layer.valueUnitMM)
            mlay.u32(0)
            for k in 0 ..< MapFormat.maxLevels {
                let t = !layer.kind.isRaster && k < layer.tolerances.count ? layer.tolerances[k] : 0
                mlay.u32(UInt32(clamping: roundHalfUp(t * 1000)))
            }
        }
        // Payloads: coarsest level first, then in tile order (SPEC.md 4.14).
        var mdat: [UInt8] = []
        let order = tiles.indices.sorted { (-tiles[$0].level, $0) < (-tiles[$1].level, $1) }
        for i in order {
            var payload = tiles[i].raw
            tiles[i].compression = MapFormat.compressionNone
            if compress {
                let z = Zlib.compress(tiles[i].raw)
                if z.count < payload.count { // tiny payloads stay uncompressed
                    payload = z
                    tiles[i].compression = MapFormat.compressionZlib
                }
            }
            tiles[i].offset = mdat.count
            tiles[i].length = payload.count
            mdat += payload
        }
        var mtil = ByteWriter()
        for t in tiles {
            mtil.u64(UInt64(t.offset))
            mtil.u32(UInt32(t.length))
            mtil.u32(UInt32(t.raw.count))
            mtil.u32(UInt32(t.layer))
            mtil.bytes.append(UInt8(t.level))
            mtil.bytes.append(t.compression)
            mtil.u16(0)
            mtil.u32(UInt32(t.count))
            mtil.u32(UInt32(t.column))
            mtil.u32(UInt32(t.row))
            mtil.u32(0)
            mtil.bbox(t.box)
        }
        let before: [Section] = [(SectionType.mapSources, srcs.bytes, sources.count),
                                 (SectionType.mapLayers, mlay.bytes, layers.count),
                                 (SectionType.mapClasses, mcls.bytes, classCount),
                                 (SectionType.mapTiles, mtil.bytes, tiles.count)]
        return (before, [(SectionType.mapData, mdat, 0)])
    }

    // MARK: Rasters

    func rasterTiles(_ layer: Layer, cs: Int) throws -> [Tile] {
        guard let r = layer.raster else { throw TVRError("layer \(layer.name): no raster") }
        let classCount = layer.classes.count
        if layer.kind == .classes {
            for k in r.values.indices where r.hasData[k] && !(0 ..< Int32(clamping: classCount)).contains(r.values[k]) {
                throw TVRError("layer \(layer.name): class index \(r.values[k]) out of range")
            }
        }
        let side = MapFormat.tileSize
        var tiles: [Tile] = []
        guard r.columns > 0, r.rows > 0 else { return tiles }
        for k in 0 ..< layer.levels {
            let b = 1 << (2 * k)
            let c0 = floorDiv(r.column, b), c1 = floorDiv(r.column + r.columns - 1, b)
            let r0 = floorDiv(r.row, b), r1 = floorDiv(r.row + r.rows - 1, b)
            let w = c1 - c0 + 1, h = r1 - r0 + 1
            var values = [Int64](repeating: 0, count: w * h)
            var has = [Bool](repeating: false, count: w * h)
            if k == 0 {
                for k0 in r.values.indices where r.hasData[k0] {
                    values[k0] = Int64(r.values[k0])
                    has[k0] = true
                }
            } else {
                // Overview cells: mean elevation rounded half up, or the most
                // frequent class (the smaller index on a tie).
                let isElevation = layer.kind == .elevation
                var sums = [Int64](repeating: 0, count: w)
                var counts = [Int](repeating: 0, count: isElevation ? w : w * classCount)
                var cellCounts = [Int](repeating: 0, count: w)
                for rr in r0 ... r1 {
                    for i in 0 ..< w {
                        sums[i] = 0
                        cellCounts[i] = 0
                    }
                    for i in counts.indices { counts[i] = 0 }
                    let first = max(r.row, rr * b), last = min(r.row + r.rows - 1, rr * b + b - 1)
                    for row0 in first ... last {
                        let base = (row0 - r.row) * r.columns
                        for i0 in 0 ..< r.columns where r.hasData[base + i0] {
                            let i = floorDiv(r.column + i0, b) - c0
                            let v = r.values[base + i0]
                            cellCounts[i] += 1
                            if isElevation {
                                sums[i] += Int64(v)
                            } else {
                                counts[i * classCount + Int(v)] += 1
                            }
                        }
                    }
                    for i in 0 ..< w where cellCounts[i] > 0 {
                        let idx = (rr - r0) * w + i
                        has[idx] = true
                        if isElevation {
                            let n = Int64(cellCounts[i])
                            values[idx] = Int64(floorDiv(Int(2 * sums[i] + n), Int(2 * n)))
                        } else {
                            var best = 0
                            for c in 1 ..< max(classCount, 1) where counts[i * classCount + c] > counts[i * classCount + best] {
                                best = c
                            }
                            values[idx] = Int64(best)
                        }
                    }
                }
            }
            let n = layer.grid >> (2 * k)
            for tr in floorDiv(r0, side) ... floorDiv(r1, side) {
                for tc in floorDiv(c0, side) ... floorDiv(c1, side) {
                    var tv = [Int64](repeating: 0, count: side * side)
                    var tm = [Bool](repeating: false, count: side * side)
                    var any = false
                    for j in 0 ..< side {
                        let row = tr * side + j
                        guard row >= r0, row <= r1 else { continue }
                        for i in 0 ..< side {
                            let col = tc * side + i
                            guard col >= c0, col <= c1 else { continue }
                            let idx = (row - r0) * w + (col - c0)
                            if has[idx] {
                                tv[j * side + i] = values[idx]
                                tm[j * side + i] = true
                                any = true
                            }
                        }
                    }
                    guard any else { continue }
                    let (raw, count) = try MapCodec.encodeRaster(layer.kind, tv, tm)
                    tiles.append(Tile(level: k, column: tc, row: tr, raw: raw, count: count,
                                      box: MapFormat.tileBox(column: tc, row: tr, cellsPerDegree: n, gridUnits: cs)))
                }
            }
        }
        return tiles
    }

    // MARK: Vectors

    typealias XY = (x: Int64, y: Int64)

    func vectorTiles(_ layer: Layer, cs: Int, sidx: (String) -> Int) throws -> [Tile] {
        let kind = layer.kind
        let csd = Double(cs)
        let span = Int64(360 * cs)
        func wrap(_ v: Int64) -> Int64 {
            var x = v
            while x >= span / 2 { x -= span }
            while x < -span / 2 { x += span }
            return x
        }
        struct Entry {
            var feature: MapCodec.GridFeature
            var box: (Int64, Int64, Int64, Int64)
            var sequence: Int
        }
        var tiles: [Tile] = []
        for (k, tolerance) in layer.tolerances.enumerated() {
            let n = layer.grid >> (2 * k)
            var byTile: [Int: [Int: [Entry]]] = [:] // row -> column -> features
            var sequence = 0
            for f in layer.features {
                if k > 0, let keep = layer.keep, !keep(k, f) { continue }
                guard (0 ..< layer.classes.count).contains(f.classIndex) else {
                    throw TVRError("layer \(layer.name): class index \(f.classIndex) out of range")
                }
                var parts: [[XY]] = []
                for (pi, part) in f.parts.enumerated() {
                    var pts: [XY] = []
                    for p in part {
                        guard p.latitude >= -90, p.latitude <= 90, p.longitude.isFinite else {
                            throw TVRError("layer \(layer.name): coordinate out of range")
                        }
                        let x = wrap(roundHalfUp(p.longitude * csd)), y = roundHalfUp(p.latitude * csd)
                        if let l = pts.last, l.x == x, l.y == y { continue }
                        pts.append((x, y))
                    }
                    if kind == .areas, pts.count > 1, pts[0].x == pts[pts.count - 1].x, pts[0].y == pts[pts.count - 1].y {
                        pts.removeLast() // rings are closed implicitly
                    }
                    if kind == .areas {
                        pts = pts.isEmpty ? [] : Array(MapData.simplify(pts + [pts[0]], tolerance, cs).dropLast())
                    } else if kind == .lines {
                        pts = MapData.simplify(pts, tolerance, cs)
                    }
                    if pts.count >= kind.minimumPoints {
                        parts.append(kind == .points ? [pts[0]] : pts)
                    } else if kind == .areas && pi == 0 {
                        parts = [] // the outer ring vanished: drop the feature
                        break
                    }
                }
                if parts.isEmpty { continue }
                var box = (Int64.max, Int64.max, Int64.min, Int64.min)
                for part in parts {
                    for p in part {
                        box = (min(box.0, p.x), min(box.1, p.y), max(box.2, p.x), max(box.3, p.y))
                    }
                }
                let cx = floorDiv(Int(box.0 + box.2), 2), cy = floorDiv(Int(box.1 + box.3), 2)
                let col = floorDiv((cx + 180 * cs) * n, MapFormat.tileSize * cs)
                let row = floorDiv((90 * cs - cy) * n, MapFormat.tileSize * cs)
                let feature = MapCodec.GridFeature(classIndex: f.classIndex, name: sidx(f.name), attribute: f.attribute,
                                                   parts: parts)
                byTile[row, default: [:]][col, default: []].append(Entry(feature: feature, box: box, sequence: sequence))
                sequence += 1
            }
            for row in byTile.keys.sorted() {
                let columns = byTile[row]!
                for col in columns.keys.sorted() {
                    // By class, then along coarse west-east bands for short deltas.
                    let entries = columns[col]!.sorted {
                        let a = ($0.feature.classIndex, floorDiv(Int($0.box.1), 2000), $0.box.0, $0.box.1, $0.sequence)
                        let b = ($1.feature.classIndex, floorDiv(Int($1.box.1), 2000), $1.box.0, $1.box.1, $1.sequence)
                        return a < b
                    }
                    var box = entries[0].box
                    for e in entries.dropFirst() {
                        box = (min(box.0, e.box.0), min(box.1, e.box.1), max(box.2, e.box.2), max(box.3, e.box.3))
                    }
                    let raw = MapCodec.encodeVectors(kind, entries.map(\.feature), origin: (box.0, box.1), wrapSpan: span)
                    tiles.append(Tile(level: k, column: col, row: row, raw: raw, count: entries.count,
                                      box: BBox(minX: Int32(box.0), minY: Int32(box.1), maxX: Int32(box.2),
                                                maxY: Int32(box.3))))
                }
            }
        }
        return tiles
    }

    /// Douglas-Peucker on grid points in a local metric frame, keeping the
    /// first and last point. Same arithmetic as the prototype, so the same
    /// points are kept.
    static func simplify(_ points: [XY], _ tolerance: Double, _ cs: Int) -> [XY] {
        if tolerance <= 0 || points.count <= 2 { return points }
        let csd = Double(cs)
        let lat0 = Double(points[0].y) / csd
        let kx = 111_319.49 * cos(lat0 * (Double.pi / 180)) / csd
        let ky = 110_946.26 / csd
        let xs = points.map { Double($0.x) * kx }
        let ys = points.map { Double($0.y) * ky }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]
        while let (a, b) = stack.popLast() {
            let ax = xs[a], ay = ys[a]
            let dx = xs[b] - ax, dy = ys[b] - ay
            let l2 = dx * dx + dy * dy
            var best = -1.0
            var bi = -1
            var k = a + 1
            while k < b {
                let px = xs[k] - ax, py = ys[k] - ay
                var ex = px, ey = py
                if l2 != 0 {
                    let t = max(0.0, min(1.0, (px * dx + py * dy) / l2))
                    ex = px - t * dx
                    ey = py - t * dy
                }
                let d = (ex * ex + ey * ey).squareRoot()
                if d > best {
                    best = d
                    bi = k
                }
                k += 1
            }
            if best > tolerance {
                keep[bi] = true
                stack.append((a, bi))
                stack.append((bi, b))
            }
        }
        return points.indices.filter { keep[$0] }.map { points[$0] }
    }

    /// Area of a ring of (longitude, latitude) in square meters, as in the
    /// prototype (for decisions such as leaving small lakes out of coarse levels).
    public static func area(_ ring: [(longitude: Double, latitude: Double)]) -> Double {
        guard let first = ring.first else { return 0 }
        let kx = 111_319.49 * cos(first.latitude * (Double.pi / 180))
        let ky = 110_946.26
        var a = 0.0
        for i in ring.indices {
            let p = ring[i], q = ring[(i + 1) % ring.count]
            a += (p.longitude * kx) * (q.latitude * ky) - (q.longitude * kx) * (p.latitude * ky)
        }
        return abs(a) / 2
    }
}

// MARK: - Adding a map to a file

public extension MapData {
    /// Returns the bytes of the `.tvr` file `file` with this map, replacing any
    /// map it has. The trail sections are copied unchanged; only `STRS` grows
    /// by the map's strings. The result equals what the prototype's
    /// `tvrmap.attach` and `tvr.Network.write` give with the same map.
    func attach(to file: Data) throws -> Data {
        let f = try TVRFile(data: file)
        var cs = 1
        for _ in 0 ..< f.coordinatePrecision { cs *= 10 }
        var strings = f.strings
        var index: [String: Int] = [:]
        for (i, s) in strings.enumerated() where index[s] == nil { index[s] = i }
        func sidx(_ s: String) -> Int {
            if let i = index[s] { return i }
            index[s] = strings.count
            strings.append(s)
            return strings.count - 1
        }
        let (before, after) = try sections(gridUnits: cs, sidx: sidx)

        var stringTable = ByteWriter()
        let encoded = strings.map { Array($0.utf8) }
        stringTable.u32(UInt32(encoded.count))
        var offset: UInt32 = 0
        stringTable.u32(0)
        for s in encoded {
            offset += UInt32(s.count)
            stringTable.u32(offset)
        }
        for s in encoded { stringTable.append(s) }

        return file.withUnsafeBytes { raw -> Data in
            let r = ByteReader(buf: raw)
            let sectionCount = Int(r.u32(24))
            let tableOffset = Int(r.u64(32))
            var kept: [(type: UInt32, flags: UInt32, bytes: [UInt8], count: Int)] = []
            var geometry: (type: UInt32, flags: UInt32, bytes: [UInt8], count: Int)?
            for i in 0 ..< sectionCount {
                let o = tableOffset + i * TVRFormat.sectionEntrySize
                let type = r.u32(o)
                let start = Int(r.u64(o + 8)), length = Int(r.u64(o + 16))
                let s = (type: type, flags: r.u32(o + 4), bytes: Array(r.slice(start ..< start + length)),
                         count: Int(r.u32(o + 28)))
                if SectionType.map.contains(type) { continue }
                if type == SectionType.geometry {
                    geometry = s
                } else if type == SectionType.strings {
                    kept.append((type: s.type, flags: s.flags, bytes: stringTable.bytes, count: s.count))
                } else {
                    kept.append(s)
                }
            }
            var out = kept
            for s in before { out.append((type: s.type, flags: 0, bytes: s.bytes, count: s.count)) }
            out.append(geometry!) // TVRFile checked that GEOM is there
            for s in after { out.append((type: s.type, flags: 0, bytes: s.bytes, count: s.count)) }

            var table = ByteWriter()
            var body: [UInt8] = []
            var pos = TVRFormat.headerSize + TVRFormat.sectionEntrySize * out.count
            for s in out {
                let pad = (8 - pos % 8) % 8
                body.append(contentsOf: [UInt8](repeating: 0, count: pad))
                pos += pad
                table.u32(s.type)
                table.u32(s.flags)
                table.u64(UInt64(pos))
                table.u64(UInt64(s.bytes.count))
                table.u32(CRC32.checksum(s.bytes))
                table.u32(UInt32(s.count))
                body.append(contentsOf: s.bytes)
                pos += s.bytes.count
            }
            var header = Array(raw[0 ..< TVRFormat.headerSize])
            func put32(_ v: UInt32, at o: Int) {
                for b in 0 ..< 4 { header[o + b] = UInt8(v >> UInt32(8 * b) & 0xFF) }
            }
            put32(UInt32(out.count), at: 24)
            put32(UInt32(TVRFormat.headerSize), at: 32)
            put32(0, at: 36)
            put32(CRC32.checksum(table.bytes, continuing: CRC32.checksum(Array(header[0 ..< 60]))), at: 60)
            return Data(header + table.bytes + body)
        }
    }
}
