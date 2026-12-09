import Foundation

// Reading map layers (SPEC.md 4.10 to 4.14, 5.3 to 5.5, section 7 rule 9).

extension TVRMap {
    /// Parses the map records. `sections` holds the ranges and counts of the
    /// map sections that are present.
    init(_ r: ByteReader, sections: [UInt32: (range: Range<Int>, count: Int)], stringCount: Int,
         gridUnits: Int) throws {
        for type in SectionType.map where sections[type] == nil {
            throw TVRError("section \(SectionType.name(type)) missing; the map sections appear together")
        }
        func records(_ type: UInt32, _ size: Int) throws -> (Range<Int>, Int) {
            let s = sections[type]!
            guard s.range.count == s.count * size else {
                throw TVRError("section \(SectionType.name(type)): length \(s.range.count) != \(s.count) x \(size)")
            }
            return (s.range, s.count)
        }
        func string(_ i: UInt32, _ what: @autoclosure () -> String) throws -> Int {
            guard Int(i) < stringCount else { throw TVRError("\(what()): string index out of range") }
            return Int(i)
        }

        let (sr, sn) = try records(SectionType.mapSources, MapFormat.sourceRecordSize)
        var sources: [MapSourceRecord] = []
        for i in 0 ..< sn {
            let o = sr.lowerBound + i * MapFormat.sourceRecordSize
            sources.append(MapSourceRecord(name: try string(r.u32(o), "source \(i)"),
                                           license: try string(r.u32(o + 4), "source \(i)"),
                                           attribution: try string(r.u32(o + 8), "source \(i)"),
                                           date: try string(r.u32(o + 12), "source \(i)"),
                                           url: try string(r.u32(o + 16), "source \(i)"), flags: r.u32(o + 20)))
        }

        let (cr, cn) = try records(SectionType.mapClasses, MapFormat.classRecordSize)
        var classes: [MapClassRecord] = []
        for i in 0 ..< cn {
            let o = cr.lowerBound + i * MapFormat.classRecordSize
            classes.append(MapClassRecord(code: r.u32(o), name: try string(r.u32(o + 4), "class \(i)"),
                                          sourceCode: try string(r.u32(o + 8), "class \(i)"), flags: r.u32(o + 12)))
        }

        let (tr, tn) = try records(SectionType.mapTiles, MapFormat.tileRecordSize)
        let dataRange = sections[SectionType.mapData]!.range
        var tiles: [MapTileRecord] = []
        for i in 0 ..< tn {
            let o = tr.lowerBound + i * MapFormat.tileRecordSize
            let offset = r.u64(o)
            let t = MapTileRecord(dataOffset: Int(clamping: offset), dataLength: Int(r.u32(o + 8)),
                                  rawLength: Int(r.u32(o + 12)), layer: Int(r.u32(o + 16)), level: Int(r.u8(o + 20)),
                                  compression: r.u8(o + 21), count: Int(r.u32(o + 24)), column: Int(r.u32(o + 28)),
                                  row: Int(r.u32(o + 32)), bbox: r.bbox(o + 40))
            guard offset <= UInt64(dataRange.count), t.dataLength <= dataRange.count - t.dataOffset else {
                throw TVRError("map tile \(i): payload out of bounds")
            }
            tiles.append(t)
        }

        let (lr, ln) = try records(SectionType.mapLayers, MapFormat.layerRecordSize)
        var layers: [MapLayerRecord] = []
        var nextTile = 0
        for i in 0 ..< ln {
            let o = lr.lowerBound + i * MapFormat.layerRecordSize
            let source = Int(r.u32(o + 8))
            let layer = MapLayerRecord(kind: r.u32(o), name: try string(r.u32(o + 4), "map layer \(i)"),
                                       source: source == 0 ? nil : source - 1, flags: r.u32(o + 12),
                                       firstClass: Int(r.u32(o + 16)), classCount: Int(r.u32(o + 20)),
                                       grid: Int(r.u32(o + 24)), levelCount: Int(r.u32(o + 28)),
                                       firstTile: Int(r.u32(o + 32)), tileCount: Int(r.u32(o + 36)),
                                       valueUnitMM: r.i32(o + 40), toleranceMM: (0 ..< 4).map { r.u32(o + 48 + 4 * $0) })
            guard source <= sources.count else { throw TVRError("map layer \(i): source out of range") }
            guard layer.firstClass + layer.classCount <= classes.count else {
                throw TVRError("map layer \(i): classes out of range")
            }
            guard (1 ... MapFormat.maxLevels).contains(layer.levelCount), layer.grid > 0,
                  layer.grid <= MapFormat.maxGrid, layer.grid % (1 << (2 * (layer.levelCount - 1))) == 0
            else { throw TVRError("map layer \(i): bad grid or level count") }
            guard layer.firstTile == nextTile, layer.firstTile + layer.tileCount <= tiles.count else {
                throw TVRError("map layer \(i): tile range not contiguous")
            }
            nextTile += layer.tileCount
            var previous: (Int, Int, Int)? = nil
            for ti in layer.tileRange {
                let t = tiles[ti]
                guard t.layer == i, t.level < layer.levelCount else {
                    throw TVRError("map tile \(ti): wrong layer or level")
                }
                let key = (t.level, t.row, t.column)
                if let p = previous, !(p < key) {
                    throw TVRError("map tile \(ti): tiles not ordered by level, row, column")
                }
                previous = key
                let n = layer.cellsPerDegree(level: t.level)
                guard t.column < ceilDiv(360 * n, MapFormat.tileSize), t.row < ceilDiv(180 * n, MapFormat.tileSize) else {
                    throw TVRError("map tile \(ti): column or row outside the grid")
                }
                if let kind = layer.layerKind, kind.isRaster {
                    guard t.bbox == MapFormat.tileBox(column: t.column, row: t.row, cellsPerDegree: n, gridUnits: gridUnits)
                    else { throw TVRError("map tile \(ti): bounding box does not match the tile") }
                }
            }
            layers.append(layer)
        }
        guard nextTile == tiles.count else { throw TVRError("map tiles not covered by layers") }
        self.sources = sources
        self.layers = layers
        self.classes = classes
        self.tiles = tiles
        self.dataRange = dataRange
    }
}

// MARK: - Decoding

public extension TVRFile {
    /// The source of a map layer, if it names one.
    func mapSource(layer: Int) -> MapSourceRecord? {
        guard let map, let s = map.layers[layer].source else { return nil }
        return map.sources[s]
    }

    /// Indices of the tiles of a layer and level whose bounding box intersects `box`.
    func mapTiles(layer: Int, level: Int, intersecting box: BBox) -> [Int] {
        guard let map else { return [] }
        return map.layers[layer].tileRange.filter { map.tiles[$0].level == level && map.tiles[$0].bbox.intersects(box) }
    }

    /// The uncompressed payload of a map tile.
    func mapTilePayload(_ index: Int) throws -> [UInt8] {
        guard let map else { throw TVRError("file has no map") }
        let t = map.tiles[index]
        return try data.withUnsafeBytes { raw -> [UInt8] in
            let start = map.dataRange.lowerBound + t.dataOffset
            let bytes = UnsafeRawBufferPointer(rebasing: raw[start ..< start + t.dataLength])
            switch t.compression {
            case MapFormat.compressionNone:
                guard t.rawLength == t.dataLength else {
                    throw TVRError("map tile \(index): raw_length != data_length without compression")
                }
                return Array(bytes)
            case MapFormat.compressionZlib:
                guard t.rawLength <= MapFormat.maxRawLength else { throw TVRError("map tile \(index): raw_length too large") }
                do {
                    return try Zlib.decompress(bytes, rawLength: t.rawLength)
                } catch {
                    throw TVRError("map tile \(index): \(error)")
                }
            default:
                throw TVRError("map tile \(index): unknown compression \(t.compression)")
            }
        }
    }

    /// Decodes a tile of an elevation or class layer.
    func decodeRasterTile(_ index: Int) throws -> MapRasterTile {
        guard let map else { throw TVRError("file has no map") }
        let t = map.tiles[index]
        let layer = map.layers[t.layer]
        guard let kind = layer.layerKind, kind.isRaster else { throw TVRError("map tile \(index): not a raster tile") }
        let payload = try mapTilePayload(index)
        do {
            let tile = try MapCodec.decodeRaster(kind, payload, classCount: layer.classCount)
            guard tile.count == t.count else { throw TVRError("count \(t.count) but \(tile.count) decoded") }
            return tile
        } catch {
            throw TVRError("map tile \(index): \(error)")
        }
    }

    /// Decodes a tile of a line, area or point layer.
    func decodeVectorTile(_ index: Int) throws -> [MapFeature] {
        guard let map else { throw TVRError("file has no map") }
        let t = map.tiles[index]
        let layer = map.layers[t.layer]
        guard let kind = layer.layerKind, !kind.isRaster else { throw TVRError("map tile \(index): not a vector tile") }
        let payload = try mapTilePayload(index)
        do {
            let features = try MapCodec.decodeVectors(kind, payload, origin: (Int64(t.bbox.minX), Int64(t.bbox.minY)),
                                                      wrapSpan: wrapSpan, classCount: layer.classCount,
                                                      stringCount: strings.count)
            guard features.count == t.count else { throw TVRError("count \(t.count) but \(features.count) decoded") }
            return features
        } catch {
            throw TVRError("map tile \(index): \(error)")
        }
    }

    /// Size figures of one map layer, from `validateMap`.
    struct MapLayerSummary: Hashable {
        public var layer: Int
        public var kind: UInt32
        public var name: String
        /// False for a layer of a kind this reader does not know: it was not decoded.
        public var known: Bool
        public var tiles: Int
        /// Bytes of payload in `MDAT`, and before compression.
        public var bytes: Int
        public var rawBytes: Int
        /// Cells with data (rasters) or features (vectors) per level.
        public var perLevel: [Int]
    }

    /// Decodes every tile of the map and checks it (SPEC.md section 7, rule 9).
    func validateMap() throws -> [MapLayerSummary] {
        guard let map else { return [] }
        var out: [MapLayerSummary] = []
        for (li, layer) in map.layers.enumerated() {
            var s = MapLayerSummary(layer: li, kind: layer.kind, name: strings[layer.name], known: layer.layerKind != nil,
                                    tiles: layer.tileCount, bytes: 0, rawBytes: 0,
                                    perLevel: [Int](repeating: 0, count: layer.levelCount))
            if let kind = layer.layerKind {
                for ti in layer.tileRange {
                    let t = map.tiles[ti]
                    if kind.isRaster {
                        _ = try decodeRasterTile(ti)
                    } else {
                        for f in try decodeVectorTile(ti) {
                            for part in f.parts {
                                for p in part where !(t.bbox.minX <= p.x && p.x <= t.bbox.maxX
                                    && t.bbox.minY <= p.y && p.y <= t.bbox.maxY) {
                                    throw TVRError("map tile \(ti): point outside the tile's bounding box")
                                }
                            }
                        }
                    }
                    s.bytes += t.dataLength
                    s.rawBytes += t.rawLength
                    s.perLevel[t.level] += t.count
                }
            }
            out.append(s)
        }
        return out
    }
}

// MARK: - Tile payloads

/// Encoding and decoding of tile payloads (SPEC.md 5.3 and 5.4).
enum MapCodec {
    static let side = MapFormat.tileSize
    static let cells = MapFormat.tileSize * MapFormat.tileSize

    // MARK: Rasters

    static func encodeMask(_ mask: [Bool], into out: inout [UInt8]) {
        if !mask.contains(false) {
            appendVarint(&out, 0)
            return
        }
        appendVarint(&out, 1)
        var runs: [UInt32] = []
        for j in 0 ..< side {
            runs.removeAll(keepingCapacity: true)
            var current = false
            var n: UInt32 = 0
            for i in 0 ..< side {
                if mask[j * side + i] == current {
                    n += 1
                } else {
                    runs.append(n)
                    current.toggle()
                    n = 1
                }
            }
            if current { runs.append(n) } // a trailing no-data run is left out
            appendVarint(&out, UInt32(runs.count))
            for n in runs { appendVarint(&out, n) }
        }
    }

    static func decodeMask(_ buf: UnsafeRawBufferPointer, _ pos: inout Int) throws -> [Bool] {
        let end = buf.count
        let kind = try readVarint(buf, &pos, end: end)
        if kind == 0 { return [Bool](repeating: true, count: cells) }
        guard kind == 1 else { throw TVRError("unknown mask kind \(kind)") }
        var mask = [Bool](repeating: false, count: cells)
        for j in 0 ..< side {
            let n = try readVarint(buf, &pos, end: end)
            var i = 0
            var current = false
            for _ in 0 ..< n {
                let length = Int(try readVarint(buf, &pos, end: end))
                guard length <= side - i else { throw TVRError("mask row longer than 256 cells") }
                if current {
                    for k in i ..< i + length { mask[j * side + k] = true }
                }
                i += length
                current.toggle()
            }
        }
        return mask
    }

    /// The prediction of SPEC.md 5.3 for cell (i, j).
    @inline(__always) static func predict(_ v: [Int64], _ m: [Bool], _ i: Int, _ j: Int, _ last: Int64) -> Int64 {
        let k = j * side + i
        let w = i > 0 && m[k - 1]
        let n = j > 0 && m[k - side]
        let nw = i > 0 && j > 0 && m[k - side - 1]
        if w && n && nw { return v[k - 1] + v[k - side] - v[k - side - 1] }
        if w { return v[k - 1] }
        if n { return v[k - side] }
        return last
    }

    /// Encodes one raster tile. `values` and `mask` hold 256 x 256 cells.
    static func encodeRaster(_ kind: MapLayerKind, _ values: [Int64], _ mask: [Bool]) throws -> (bytes: [UInt8], count: Int) {
        var out: [UInt8] = []
        encodeMask(mask, into: &out)
        var count = 0
        if kind == .elevation {
            var last: Int64 = 0
            for j in 0 ..< side {
                for i in 0 ..< side where mask[j * side + i] {
                    let v = values[j * side + i]
                    let residual = v - predict(values, mask, i, j, last)
                    guard let r = Int32(exactly: residual) else { throw TVRError("elevation residual out of range") }
                    appendVarint(&out, zigzagEncode(r))
                    last = v
                    count += 1
                }
            }
        } else {
            var runClass: Int64 = -1
            var runLength = 0
            for k in 0 ..< cells where mask[k] {
                count += 1
                if values[k] == runClass {
                    runLength += 1
                } else {
                    if runLength > 0 {
                        appendVarint(&out, UInt32(runClass))
                        appendVarint(&out, UInt32(runLength))
                    }
                    runClass = values[k]
                    runLength = 1
                }
            }
            if runLength > 0 {
                appendVarint(&out, UInt32(runClass))
                appendVarint(&out, UInt32(runLength))
            }
        }
        return (out, count)
    }

    static func decodeRaster(_ kind: MapLayerKind, _ payload: [UInt8], classCount: Int) throws -> MapRasterTile {
        try payload.withUnsafeBytes { buf -> MapRasterTile in
            var pos = 0
            let end = buf.count
            let mask = try decodeMask(buf, &pos)
            var values = [Int32](repeating: 0, count: cells)
            var count = 0
            if kind == .elevation {
                var wide = [Int64](repeating: 0, count: cells)
                var last: Int64 = 0
                for j in 0 ..< side {
                    for i in 0 ..< side where mask[j * side + i] {
                        let u = try readVarint(buf, &pos, end: end)
                        let v = predict(wide, mask, i, j, last) + Int64(zigzagDecode(u))
                        guard let v32 = Int32(exactly: v) else { throw TVRError("elevation out of range") }
                        wide[j * side + i] = v
                        values[j * side + i] = v32
                        last = v
                        count += 1
                    }
                }
            } else {
                let total = mask.reduce(0) { $0 + ($1 ? 1 : 0) }
                var k = 0 // next cell with data
                var filled = 0
                while filled < total {
                    let c = Int(try readVarint(buf, &pos, end: end))
                    let n = Int(try readVarint(buf, &pos, end: end))
                    guard c < classCount else { throw TVRError("class index \(c) out of range") }
                    guard n > 0, filled + n <= total else { throw TVRError("bad class run") }
                    var left = n
                    while left > 0 {
                        if mask[k] {
                            values[k] = Int32(c)
                            left -= 1
                        }
                        k += 1
                    }
                    filled += n
                }
                count = total
            }
            guard pos == end else { throw TVRError("raster payload has \(end - pos) unused bytes") }
            return MapRasterTile(values: values, hasData: mask, count: count)
        }
    }

    // MARK: Vectors

    /// A feature ready for a tile: class index, name string index, attribute
    /// and parts of grid points.
    struct GridFeature {
        var classIndex: Int
        var name: Int
        var attribute: UInt32
        var parts: [[(x: Int64, y: Int64)]]
    }

    static func encodeVectors(_ kind: MapLayerKind, _ features: [GridFeature], origin: (Int64, Int64),
                              wrapSpan u: Int64) -> [UInt8] {
        var out: [UInt8] = []
        appendVarint(&out, UInt32(features.count))
        var (px, py) = origin
        let half = u / 2
        for f in features {
            appendVarint(&out, UInt32(f.classIndex))
            appendVarint(&out, UInt32(f.name))
            appendVarint(&out, f.attribute)
            if kind != .points { appendVarint(&out, UInt32(f.parts.count)) }
            for part in f.parts {
                if kind != .points { appendVarint(&out, UInt32(part.count)) }
                for (x, y) in part {
                    let dx = Int64(floorMod(Int(x - px + half), Int(u))) - half // wrapped difference, SPEC.md 5.2
                    appendVarint(&out, zigzagEncode(Int32(dx)))
                    appendVarint(&out, zigzagEncode(Int32(y - py)))
                    px = x
                    py = y
                }
            }
        }
        return out
    }

    static func decodeVectors(_ kind: MapLayerKind, _ payload: [UInt8], origin: (Int64, Int64), wrapSpan u: Int64,
                              classCount: Int, stringCount: Int) throws -> [MapFeature] {
        try payload.withUnsafeBytes { buf -> [MapFeature] in
            var pos = 0
            let end = buf.count
            let half = u / 2
            var (px, py) = origin
            let n = Int(try readVarint(buf, &pos, end: end))
            var features: [MapFeature] = []
            features.reserveCapacity(min(n, end))
            for _ in 0 ..< n {
                let c = Int(try readVarint(buf, &pos, end: end))
                let name = Int(try readVarint(buf, &pos, end: end))
                let attribute = try readVarint(buf, &pos, end: end)
                guard c < classCount else { throw TVRError("class index \(c) out of range") }
                guard name < stringCount else { throw TVRError("string index \(name) out of range") }
                var partCount = 1
                if kind != .points {
                    partCount = Int(try readVarint(buf, &pos, end: end))
                    guard partCount >= 1 else { throw TVRError("feature without parts") }
                }
                var parts: [[MapPoint]] = []
                for _ in 0 ..< partCount {
                    var pointCount = 1
                    if kind != .points {
                        pointCount = Int(try readVarint(buf, &pos, end: end))
                        guard pointCount >= kind.minimumPoints else { throw TVRError("part with \(pointCount) points") }
                        guard pointCount <= end - pos else { throw TVRError("payload ends inside a part") }
                    }
                    var points: [MapPoint] = []
                    points.reserveCapacity(pointCount)
                    for _ in 0 ..< pointCount {
                        let dx = Int64(zigzagDecode(try readVarint(buf, &pos, end: end)))
                        let dy = Int64(zigzagDecode(try readVarint(buf, &pos, end: end)))
                        var x = px + dx
                        while x >= half { x -= u }
                        while x < -half { x += u }
                        px = x
                        py += dy
                        guard let x32 = Int32(exactly: px), let y32 = Int32(exactly: py) else {
                            throw TVRError("point out of range")
                        }
                        points.append(MapPoint(x: x32, y: y32))
                    }
                    parts.append(points)
                }
                features.append(MapFeature(classIndex: c, name: name, attribute: attribute, parts: parts))
            }
            guard pos == end else { throw TVRError("vector payload has \(end - pos) unused bytes") }
            return features
        }
    }
}
