import Foundation

/// Writes a `TrailNetwork` as `.tvr` (SPEC.md 3 to 6, writing guide 8.1).
/// Port of `Network.write` in tools/prototype/tvr.py, with one difference:
/// level 0 is written as it is in the network (no simplification), because
/// the editor simplifies explicitly and saving twice must not erode the line.
struct TVRWriter {
    let options: TVRWriteOptions

    func write(_ net: TrailNetwork) throws -> [UInt8] {
        guard (5...7).contains(options.coordPrecision), (0...2).contains(options.elevationPrecision) else {
            throw TrailFileError("Genauigkeit außerhalb des erlaubten Bereichs (p 5–7, q 0–2).")
        }
        guard (2...65536).contains(options.maxChunkVertices) else {
            throw TrailFileError("Chunk-Größe muss zwischen 2 und 65.536 liegen.")
        }
        guard !net.edges.isEmpty else { throw TrailFileError("Der Trail enthält keine Abschnitte.") }
        if let problem = net.problems().first { throw TrailFileError(problem) }

        let hasZ = net.hasElevation
        let grid = Grid(p: options.coordPrecision, q: options.elevationPrecision, hasElevation: hasZ)

        // nodes actually used by edges, in network order
        let used = Set(net.edges.flatMap { [$0.start, $0.end] })
        let nodes = net.nodes.filter { used.contains($0.id) }
        var nodeIndex: [TrailID: Int] = [:]
        for (i, n) in nodes.enumerated() { nodeIndex[n.id] = i }
        let nodeGrid = nodes.map { grid.quantize($0.coord) }

        // level-0 geometry on the grid
        var edgePts: [[GridPoint]] = []
        for e in net.edges {
            let s = nodeGrid[nodeIndex[e.start]!], t = nodeGrid[nodeIndex[e.end]!]
            var q = Geodesy.densify(e.points).map { grid.quantize($0) }
            q[0] = s
            q[q.count - 1] = t
            var out = [s]
            for v in q.dropFirst().dropLast() where !v.sameHorizontal(out[out.count - 1]) { out.append(v) }
            if out.count > 1 && t.sameHorizontal(out[out.count - 1]) { out[out.count - 1] = t } else { out.append(t) }
            if out.count < 2 || (out.count == 2 && out[0].sameHorizontal(out[1])) {
                throw TrailFileError("Abschnitt „\(e.name)“ ist auf dem Raster kürzer als ein Punkt.")
            }
            edgePts.append(out)
        }

        // levels of detail: nested Douglas–Peucker on level 0, horizontal
        let importances = edgePts.map { pts in Geodesy.importance(pts.map { grid.coordinate($0) }) }
        var levelTols = [options.level0Tolerance]
        var levelIdx: [[[Int]]] = [edgePts.map { Array($0.indices) }]
        for tol in options.levelTolerances.sorted() where tol > options.level0Tolerance {
            let idx = importances.map { imp in imp.indices.filter { imp[$0] > tol } }
            let n = idx.reduce(0) { $0 + $1.count }
            let prev = levelIdx[levelIdx.count - 1].reduce(0) { $0 + $1.count }
            if Double(n) >= 0.8 * Double(prev) { continue } // hardly removes vertices
            levelTols.append(tol)
            levelIdx.append(idx)
        }

        // distances, ascent, descent
        let cum: [[Double]] = edgePts.map { pts in
            var c = [0.0]
            for i in 1..<pts.count { c.append(c[i - 1] + grid.distance(pts[i - 1], pts[i])) }
            return c
        }
        let lengthMM = cum.map { UInt64(($0.last! * 1000).rounded()) }
        let ad: [(UInt32, UInt32)] = edgePts.map { pts in
            guard hasZ else { return (0, 0) }
            let r = Geodesy.ascentDescent(pts.map { grid.coordinate($0) })
            return (UInt32((r.up * 10).rounded()), UInt32((r.down * 10).rounded()))
        }

        // chunks per level
        struct Chunk {
            var edge: Int, first: Int, count: Int, anchor: GridPoint, startMM: UInt64, box: GridBox
            var payload: [UInt8], offset = 0
        }
        var chunks: [[Chunk]] = []
        for li in levelTols.indices {
            var list: [Chunk] = []
            for ei in edgePts.indices {
                let idx = levelIdx[li][ei]
                let n = idx.count
                var start = 0
                while true {
                    let end = min(start + options.maxChunkVertices - 1, n - 1)
                    let vs = idx[start...end].map { edgePts[ei][$0] }
                    var w = ByteWriter()
                    for k in 1..<vs.count {
                        w.zigzag(Int32(grid.wrap(vs[k].x - vs[k - 1].x)))
                        w.zigzag(Int32(vs[k].y - vs[k - 1].y))
                        if hasZ { w.zigzag(Int32(vs[k].z - vs[k - 1].z)) }
                    }
                    list.append(Chunk(edge: ei, first: start, count: vs.count, anchor: vs[0],
                                      startMM: UInt64((cum[ei][idx[start]] * 1000).rounded()),
                                      box: GridBox(vs), payload: w.bytes))
                    if end == n - 1 { break }
                    start = end
                }
            }
            chunks.append(list)
        }
        var geom = ByteWriter()
        for li in levelTols.indices.reversed() { // coarsest first (SPEC.md 8.4)
            for ci in chunks[li].indices {
                chunks[li][ci].offset = geom.count
                geom.append(chunks[li][ci].payload)
            }
        }

        // strings
        var strings = [""]
        var stringIndex = ["": 0]
        func sidx(_ s: String) -> UInt32 {
            if let i = stringIndex[s] { return UInt32(i) }
            stringIndex[s] = strings.count
            strings.append(s)
            return UInt32(strings.count - 1)
        }

        var nodeTab = ByteWriter()
        for (i, n) in nodes.enumerated() {
            nodeTab.u64(n.id)
            nodeTab.i32(Int32(nodeGrid[i].x))
            nodeTab.i32(Int32(nodeGrid[i].y))
            nodeTab.i32(Int32(nodeGrid[i].z))
            nodeTab.u32(0)
        }
        var edgeIndex: [TrailID: Int] = [:]
        var edgeTab = ByteWriter()
        for (ei, e) in net.edges.enumerated() {
            edgeIndex[e.id] = ei
            edgeTab.u64(e.id)
            edgeTab.u32(UInt32(nodeIndex[e.start]!))
            edgeTab.u32(UInt32(nodeIndex[e.end]!))
            edgeTab.u32(sidx(e.name))
            edgeTab.u32(0)
            edgeTab.u64(lengthMM[ei])
            edgeTab.u32(ad[ei].0)
            edgeTab.u32(ad[ei].1)
            edgeTab.u32(UInt32(edgePts[ei].count))
            edgeTab.u32(0)
            GridBox(edgePts[ei]).write(to: &edgeTab)
        }
        var routeIndex: [TrailID: Int] = [:]
        for (ri, r) in net.routes.enumerated() { routeIndex[r.id] = ri }
        var rtel: [UInt32] = []
        var routTab = ByteWriter()
        for r in net.routes {
            let first = rtel.count
            var length: UInt64 = 0, up: UInt32 = 0, down: UInt32 = 0
            for entry in r.entries {
                let ei = edgeIndex[entry.edge]!
                rtel.append(UInt32(ei) << 1 | (entry.reversed ? 1 : 0))
                length += lengthMM[ei]
                if entry.reversed { up += ad[ei].1; down += ad[ei].0 } else { up += ad[ei].0; down += ad[ei].1 }
            }
            routTab.u64(r.id)
            routTab.u32(sidx(r.name))
            routTab.u32(0)
            routTab.u32(r.alternateOf.flatMap { routeIndex[$0] }.map { UInt32($0 + 1) } ?? 0)
            routTab.u32(UInt32(first))
            routTab.u32(UInt32(r.entries.count))
            routTab.u32(0)
            routTab.u64(length)
            routTab.u32(up)
            routTab.u32(down)
        }
        var rtelTab = ByteWriter()
        for v in rtel { rtelTab.u32(v) }

        var levlTab = ByteWriter(), chnkTab = ByteWriter()
        var nchunks = 0
        for li in levelTols.indices {
            levlTab.u32(UInt32((levelTols[li] * 1000).rounded()))
            levlTab.u32(UInt32(nchunks))
            levlTab.u32(UInt32(chunks[li].count))
            levlTab.u32(0)
            for c in chunks[li] {
                chnkTab.u64(UInt64(c.offset))
                chnkTab.u32(UInt32(c.payload.count))
                chnkTab.u32(UInt32(c.edge))
                chnkTab.u32(UInt32(c.first))
                chnkTab.u32(UInt32(c.count))
                chnkTab.i32(Int32(c.anchor.x))
                chnkTab.i32(Int32(c.anchor.y))
                chnkTab.i32(Int32(c.anchor.z))
                chnkTab.u32(0)
                chnkTab.u64(c.startMM)
                c.box.write(to: &chnkTab)
            }
            nchunks += chunks[li].count
        }

        var tagRows: [(UInt32, UInt32, UInt32, UInt32)] = []
        for (k, v) in net.tags.sorted(by: { $0.key < $1.key }) { tagRows.append((0, 0, sidx(k), sidx(v))) }
        for (ei, e) in net.edges.enumerated() {
            for (k, v) in e.tags.sorted(by: { $0.key < $1.key }) { tagRows.append((2, UInt32(ei), sidx(k), sidx(v))) }
        }
        for (ri, r) in net.routes.enumerated() {
            for (k, v) in r.tags.sorted(by: { $0.key < $1.key }) { tagRows.append((3, UInt32(ri), sidx(k), sidx(v))) }
        }
        tagRows.sort { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }
        var tagsTab = ByteWriter()
        for t in tagRows { tagsTab.u32(t.0); tagsTab.u32(t.1); tagsTab.u32(t.2); tagsTab.u32(t.3) }

        var strs = ByteWriter()
        let enc = strings.map { Array($0.utf8) }
        strs.u32(UInt32(enc.count))
        var off: UInt32 = 0
        strs.u32(0)
        for s in enc { off += UInt32(s.count); strs.u32(off) }
        for s in enc { strs.append(s) }

        let sections: [(String, [UInt8], Int, Bool)] = [
            ("STRS", strs.bytes, 0, true), ("TAGS", tagsTab.bytes, tagRows.count, false),
            ("NODE", nodeTab.bytes, nodes.count, true), ("EDGE", edgeTab.bytes, net.edges.count, true),
            ("ROUT", routTab.bytes, net.routes.count, true), ("RTEL", rtelTab.bytes, rtel.count, true),
            ("LEVL", levlTab.bytes, levelTols.count, true), ("CHNK", chnkTab.bytes, nchunks, true),
            ("GEOM", geom.bytes, 0, true),
        ]

        let tableOffset = 64
        var pos = tableOffset + 32 * sections.count
        var table = ByteWriter()
        var body = ByteWriter()
        for (type, data, count, critical) in sections {
            let pad = (8 - pos % 8) % 8
            for _ in 0..<pad { body.u8(0) }
            pos += pad
            table.append(FourCC.code(type))
            table.u32(critical ? 1 : 0)
            table.u64(UInt64(pos))
            table.u64(UInt64(data.count))
            table.u32(CRC32.checksum(data))
            table.u32(UInt32(count))
            body.append(data)
            pos += data.count
        }

        var hdr = ByteWriter()
        hdr.append([0x89, 0x54, 0x56, 0x52, 0x0D, 0x0A, 0x1A, 0x0A])
        hdr.u16(0)
        hdr.u16(1)
        hdr.u32(64)
        hdr.u32(hasZ ? 1 : 0)
        hdr.i8(Int8(options.coordPrecision))
        hdr.i8(Int8(options.elevationPrecision))
        hdr.u16(0)
        hdr.u32(UInt32(sections.count))
        hdr.u32(0)
        hdr.u64(UInt64(tableOffset))
        GridBox(edgePts.joined()).write(to: &hdr)
        hdr.u32(0)
        let crc = CRC32.checksum(hdr.bytes + table.bytes)
        hdr.u32(crc)
        precondition(hdr.count == 64)
        return hdr.bytes + table.bytes + body.bytes
    }
}
