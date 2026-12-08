import Foundation

/// Reads and checks a `.tvr` file (SPEC.md 3 to 5 and the main points of 7).
/// Port of the `Tvr` class in tools/prototype/tvr.py.
struct TVRReader {
    let r: ByteReader

    init(_ data: Data) { r = ByteReader([UInt8](data)) }

    private struct Section { var offset: Int; var length: Int; var count: Int; var flags: UInt32 }

    func read() throws -> TVRReadResult {
        let b = r.bytes
        guard b.count >= 64 else { throw TrailFileError("Die Datei ist zu kurz für eine .tvr-Datei.") }
        guard Array(b[0..<8]) == [0x89, 0x54, 0x56, 0x52, 0x0D, 0x0A, 0x1A, 0x0A] else {
            throw TrailFileError("Keine .tvr-Datei (Kennung fehlt).")
        }
        let vmaj = Int(try r.u16(8)), vmin = Int(try r.u16(10))
        guard vmaj == 0 else { throw TrailFileError("Version \(vmaj).\(vmin) wird nicht unterstützt.") }
        guard try r.u32(12) == 64 else { throw TrailFileError("Ungültige Kopfgröße.") }
        let flags = try r.u32(16)
        let p = Int(try r.i8(20)), q = Int(try r.i8(21))
        guard (5...7).contains(p), (0...2).contains(q) else { throw TrailFileError("Genauigkeit außerhalb des Bereichs.") }
        let nsec = Int(try r.u32(24))
        let toff = Int(try r.u64(32))
        guard toff >= 64, nsec < 4096 else { throw TrailFileError("Abschnittstabelle ungültig.") }
        let table = try r.slice(toff, nsec * 32)
        guard try r.u32(60) == CRC32.checksum(Array(b[0..<60]) + Array(table)) else {
            throw TrailFileError("Prüfsumme des Dateikopfs stimmt nicht.")
        }
        let hasZ = flags & 1 != 0
        let grid = Grid(p: p, q: q, hasElevation: hasZ)

        let recordSizes = ["NODE": 24, "EDGE": 64, "ROUT": 48, "RTEL": 4, "LEVL": 16, "CHNK": 64, "TAGS": 16]
        var sections: [String: Section] = [:]
        var infoSections: [TVRFileInfo.Section] = []
        var warnings: [String] = []
        for i in 0..<nsec {
            let e = toff + i * 32
            let type = FourCC.name(try r.slice(e, 4))
            let sflags = try r.u32(e + 4)
            let off = Int(try r.u64(e + 8)), len = Int(try r.u64(e + 16))
            let crc = try r.u32(e + 24), count = Int(try r.u32(e + 28))
            guard sections[type] == nil else { throw TrailFileError("Abschnitt \(type) kommt doppelt vor.") }
            let data = try r.slice(off, len)
            guard CRC32.checksum(data) == crc else { throw TrailFileError("Prüfsumme von \(type) stimmt nicht.") }
            let known = recordSizes[type] != nil || type == "STRS" || type == "GEOM"
            if !known {
                if sflags & 1 != 0 { throw TrailFileError("Unbekannter kritischer Abschnitt \(type).") }
                warnings.append("Unbekannter Abschnitt \(type) ignoriert.")
                continue
            }
            if let rs = recordSizes[type], len != count * rs {
                throw TrailFileError("Abschnitt \(type) hat eine falsche Länge.")
            }
            sections[type] = Section(offset: off, length: len, count: count, flags: sflags)
            infoSections.append(.init(type: type, bytes: len, records: count))
        }
        for t in ["STRS", "NODE", "EDGE", "ROUT", "RTEL", "LEVL", "CHNK", "GEOM"] where sections[t] == nil {
            throw TrailFileError("Pflichtabschnitt \(t) fehlt.")
        }

        // strings
        let ss = sections["STRS"]!
        let n = Int(try r.u32(ss.offset))
        guard n >= 1, 4 * (n + 2) <= ss.length else { throw TrailFileError("Zeichentabelle ungültig.") }
        let base = ss.offset + 4 * (n + 2)
        var strings: [String] = []
        strings.reserveCapacity(n)
        var prev = Int(try r.u32(ss.offset + 4))
        guard prev == 0 else { throw TrailFileError("Zeichentabelle ungültig.") }
        for i in 0..<n {
            let next = Int(try r.u32(ss.offset + 4 + 4 * (i + 1)))
            guard next >= prev, base + next <= ss.offset + ss.length else { throw TrailFileError("Zeichentabelle ungültig.") }
            strings.append(String(decoding: try r.slice(base + prev, next - prev), as: UTF8.self))
            prev = next
        }
        func str(_ i: UInt32) throws -> String {
            guard Int(i) < strings.count else { throw TrailFileError("Zeichenindex außerhalb des Bereichs.") }
            return strings[Int(i)]
        }

        // nodes
        let ns = sections["NODE"]!
        var nodes: [TrailNode] = []
        var nodeGrid: [GridPoint] = []
        for i in 0..<ns.count {
            let o = ns.offset + 24 * i
            let g = GridPoint(x: Int(try r.i32(o + 8)), y: Int(try r.i32(o + 12)), z: Int(try r.i32(o + 16)))
            nodeGrid.append(g)
            nodes.append(TrailNode(id: try r.u64(o), coord: grid.coordinate(g)))
        }

        // edges
        let es = sections["EDGE"]!
        struct EdgeRec { var id: UInt64; var start: Int; var end: Int; var name: String; var vertexCount: Int }
        var edgeRecs: [EdgeRec] = []
        for i in 0..<es.count {
            let o = es.offset + 64 * i
            let s = Int(try r.u32(o + 8)), t = Int(try r.u32(o + 12))
            guard s < nodes.count, t < nodes.count else { throw TrailFileError("Abschnitt verweist auf fehlenden Knoten.") }
            if try r.u32(o + 20) & 0xF != 0 { warnings.append("Abschnitt mit unbekannter Geometrieart.") }
            edgeRecs.append(EdgeRec(id: try r.u64(o), start: s, end: t, name: try str(try r.u32(o + 16)),
                                    vertexCount: Int(try r.u32(o + 40))))
        }

        // levels and chunks
        let ls = sections["LEVL"]!, cs = sections["CHNK"]!, gs = sections["GEOM"]!
        guard ls.count >= 1 else { throw TrailFileError("Die Datei enthält keine Detailstufe.") }
        var levels: [TVRFileInfo.Level] = []
        var level0: [[GridPoint]] = []
        var expectChunk = 0
        for li in 0..<ls.count {
            let o = ls.offset + 16 * li
            let tol = Double(try r.u32(o)) / 1000
            let first = Int(try r.u32(o + 4)), count = Int(try r.u32(o + 8))
            guard first == expectChunk, first + count <= cs.count else {
                throw TrailFileError("Detailstufen und Chunks passen nicht zusammen.")
            }
            expectChunk += count
            var verts = [[GridPoint]?](repeating: nil, count: edgeRecs.count)
            var payload = 0
            for ci in first..<(first + count) {
                let c = cs.offset + 64 * ci
                let goff = Int(try r.u64(c)), glen = Int(try r.u32(c + 8))
                let ei = Int(try r.u32(c + 12)), fv = Int(try r.u32(c + 16)), vc = Int(try r.u32(c + 20))
                guard ei < edgeRecs.count, (2...65536).contains(vc), goff + glen <= gs.length else {
                    throw TrailFileError("Chunk \(ci) ist ungültig.")
                }
                var g = GridPoint(x: Int(try r.i32(c + 24)), y: Int(try r.i32(c + 28)), z: Int(try r.i32(c + 32)))
                var vs = [g]
                vs.reserveCapacity(vc)
                var pos = gs.offset + goff
                let end = pos + glen
                for _ in 1..<vc {
                    g.x = grid.wrap(g.x + Int(try r.zigzag(&pos, end: end)))
                    g.y += Int(try r.zigzag(&pos, end: end))
                    if hasZ { g.z += Int(try r.zigzag(&pos, end: end)) }
                    vs.append(g)
                }
                guard pos == end else { throw TrailFileError("Chunk \(ci) hat überzählige Bytes.") }
                payload += glen
                if var existing = verts[ei] {
                    guard fv == existing.count - 1, existing[existing.count - 1] == vs[0] else {
                        throw TrailFileError("Chunks von Abschnitt \(ei) überlappen nicht korrekt.")
                    }
                    existing += vs.dropFirst()
                    verts[ei] = existing
                } else {
                    guard fv == 0 else { throw TrailFileError("Abschnitt \(ei) beginnt nicht bei Punkt 0.") }
                    verts[ei] = vs
                }
            }
            var total = 0
            for (ei, e) in edgeRecs.enumerated() {
                guard let vs = verts[ei] else { throw TrailFileError("Abschnitt \(ei) fehlt in Detailstufe \(li).") }
                guard vs[0] == nodeGrid[e.start], vs[vs.count - 1] == nodeGrid[e.end] else {
                    throw TrailFileError("Abschnitt \(ei) endet nicht an seinen Knoten.")
                }
                total += vs.count
            }
            levels.append(.init(toleranceMeters: tol, chunkCount: count, vertexCount: total, payloadBytes: payload))
            if li == 0 { level0 = verts.map { $0! } }
        }

        var edges: [TrailEdge] = []
        for (ei, e) in edgeRecs.enumerated() {
            guard level0[ei].count == e.vertexCount else {
                throw TrailFileError("Punktzahl von Abschnitt \(ei) stimmt nicht.")
            }
            edges.append(TrailEdge(id: e.id, start: nodes[e.start].id, end: nodes[e.end].id, name: e.name,
                                   points: level0[ei].map { grid.coordinate($0) }))
        }

        // routes
        let rs = sections["ROUT"]!, rt = sections["RTEL"]!
        var rtel: [UInt32] = []
        for i in 0..<rt.count { rtel.append(try r.u32(rt.offset + 4 * i)) }
        struct RouteRec { var id: UInt64; var name: String; var alt: Int; var entries: [RouteEntry] }
        var routeRecs: [RouteRec] = []
        for i in 0..<rs.count {
            let o = rs.offset + 48 * i
            let first = Int(try r.u32(o + 20)), count = Int(try r.u32(o + 24))
            guard count >= 1, first + count <= rtel.count else { throw TrailFileError("Route \(i) ist ungültig.") }
            var entries: [RouteEntry] = []
            for v in rtel[first..<(first + count)] {
                let ei = Int(v >> 1)
                guard ei < edges.count else { throw TrailFileError("Route \(i) verweist auf fehlenden Abschnitt.") }
                entries.append(RouteEntry(edge: edges[ei].id, reversed: v & 1 == 1))
            }
            let alt = Int(try r.u32(o + 16))
            guard alt <= rs.count else { throw TrailFileError("Route \(i): ungültige Alternative.") }
            routeRecs.append(RouteRec(id: try r.u64(o), name: try str(try r.u32(o + 8)), alt: alt, entries: entries))
        }
        var routes = routeRecs.map { TrailRoute(id: $0.id, name: $0.name, entries: $0.entries,
                                                alternateOf: $0.alt == 0 ? nil : routeRecs[$0.alt - 1].id) }

        // tags
        var fileTags: [String: String] = [:]
        if let ts = sections["TAGS"] {
            for i in 0..<ts.count {
                let o = ts.offset + 16 * i
                let kind = try r.u32(o), idx = Int(try r.u32(o + 4))
                let k = try str(try r.u32(o + 8)), v = try str(try r.u32(o + 12))
                switch kind {
                case 0: fileTags[k] = v
                case 2 where idx < edges.count: edges[idx].tags[k] = v
                case 3 where idx < routes.count: routes[idx].tags[k] = v
                default: break // node tags are not edited yet
                }
            }
        }

        // Problems such as routes that do not connect are reported, not fixed:
        // the editor shows them and the user decides.
        let network = TrailNetwork(nodes: nodes, edges: edges, routes: routes, tags: fileTags)
        warnings += network.problems()

        var options = TVRWriteOptions()
        options.coordPrecision = p
        options.elevationPrecision = q
        options.level0Tolerance = levels[0].toleranceMeters
        options.levelTolerances = levels.dropFirst().map(\.toleranceMeters)
        let info = TVRFileInfo(byteCount: b.count, versionMajor: vmaj, versionMinor: vmin, coordPrecision: p,
                               elevationPrecision: q, hasElevation: hasZ, levels: levels,
                               sections: infoSections, warnings: warnings)
        return TVRReadResult(network: network, info: info, options: options)
    }
}

/// The current `TrailCodec`: Swift port of the Python prototype.
public struct PrototypeCodec: TrailCodec {
    public init() {}

    public func readTVR(_ data: Data) throws -> TVRReadResult { try TVRReader(data).read() }

    public func writeTVR(_ network: TrailNetwork, options: TVRWriteOptions) throws -> Data {
        Data(try TVRWriter(options: options).write(network))
    }

    public func importGPX(_ data: Data, options: GPXImportOptions) throws -> TrailNetwork {
        try GPXImport.network(from: GPXParser.parse(data), options: options)
    }

    public func exportGPX(_ network: TrailNetwork) throws -> Data { GPXExport.data(network) }
}
