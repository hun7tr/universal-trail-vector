import Foundation

extension TVRFile {
    /// Decoded geometry produced by `validate()`.
    public struct ValidationResult {
        /// Vertices per level and edge.
        public let vertices: [[[GridPoint]]]
        /// For each level and edge, the level-0 index of every vertex.
        public let levelZeroIndex: [[[Int]]]
        /// For each edge, the level-0 running distance in meters at every vertex.
        public let cumulativeMeters: [[Double]]
    }

    func warn(_ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
    }

    /// Checks all rules of SPEC.md section 7 and returns the decoded geometry.
    @discardableResult
    public func validate() throws -> ValidationResult {
        func checkIDs(_ ids: [UInt64], _ kind: String) throws {
            guard !ids.contains(0), Set(ids).count == ids.count else {
                throw TVRError("\(kind) ids must be unique and non-zero")
            }
        }
        try checkIDs(nodes.map(\.id), "node")
        try checkIDs(edges.map(\.id), "edge")
        try checkIDs(routes.map(\.id), "route")
        for e in edges where e.geometryKind != 0 { warn("edge with unknown geometry_kind") }
        for (a, b) in zip(tags, tags.dropFirst()) {
            let ka = [UInt64(a.kind), UInt64(a.index), UInt64(a.key)]
            let kb = [UInt64(b.kind), UInt64(b.index), UInt64(b.key)]
            if kb.lexicographicallyPrecedes(ka) { throw TVRError("TAGS not sorted by (kind, index, key)") }
        }

        // Decode every level and check the chunk rules (SPEC.md 4.8).
        var levelVertices: [[[GridPoint]]] = []
        for li in levels.indices {
            var perEdge: [[GridPoint]] = []
            for ei in edges.indices {
                var vs: [GridPoint] = []
                for ci in edgeChunks[li][ei] {
                    let c = chunks[ci]
                    let cv = try decodeChunk(ci)
                    guard BBox(points: cv) == c.bbox else { throw TVRError("chunk \(ci): bbox mismatch") }
                    if vs.isEmpty {
                        guard c.firstVertex == 0 else {
                            throw TVRError("edge \(ei) level \(li): first chunk does not start at vertex 0")
                        }
                        vs = cv
                    } else {
                        guard c.firstVertex == vs.count - 1, vs[vs.count - 1] == cv[0] else {
                            throw TVRError("edge \(ei) level \(li): chunks do not overlap by one vertex")
                        }
                        vs.append(contentsOf: cv.dropFirst())
                    }
                }
                let e = edges[ei]
                guard vs.first == nodes[e.startNode].point, vs.last == nodes[e.endNode].point else {
                    throw TVRError("edge \(ei) level \(li): ends do not match nodes")
                }
                perEdge.append(vs)
            }
            levelVertices.append(perEdge)
        }

        // Level 0: vertex counts, distances, bounding boxes.
        var cumulative: [[Double]] = []
        for (ei, e) in edges.enumerated() {
            let vs = levelVertices[0][ei]
            guard vs.count == e.vertexCount else {
                throw TVRError("edge \(ei): vertex_count \(e.vertexCount) != \(vs.count)")
            }
            var c = [0.0]
            c.reserveCapacity(vs.count)
            for k in 1 ..< vs.count {
                if vs[k - 1].sameHorizontal(vs[k]) { warn("edge \(ei): zero-length segment") }
                let d = segmentMeters(vs[k - 1], vs[k])
                if d > TVRFormat.maxSegmentMeters { warn("edge \(ei): level-0 segment longer than 1 km") }
                c.append(c[k - 1] + d)
            }
            cumulative.append(c)
            guard abs(Double(roundHalfUp(c[c.count - 1] * 1000)) - Double(e.lengthMM)) <= 1 else {
                throw TVRError("edge \(ei): length_mm \(e.lengthMM) does not match the geometry")
            }
            guard BBox(points: vs) == e.bbox else { throw TVRError("edge \(ei): bbox mismatch") }
        }
        var all = BBox(minX: .max, minY: .max, maxX: .min, maxY: .min)
        for e in edges {
            all = BBox(minX: min(all.minX, e.bbox.minX), minY: min(all.minY, e.bbox.minY),
                       maxX: max(all.maxX, e.bbox.maxX), maxY: max(all.maxY, e.bbox.maxY))
        }
        if !edges.isEmpty, all != bbox { throw TVRError("file bbox mismatch") }

        // Nested levels (SPEC.md 4.7): map every vertex to its level-0 index.
        var maps: [[[Int]]] = [levelVertices[0].map { Array($0.indices) }]
        for li in levels.indices.dropFirst() {
            var m: [[Int]] = []
            for ei in edges.indices {
                let parent = levelVertices[li - 1][ei]
                let parentMap = maps[li - 1][ei]
                var j = 0
                var out: [Int] = []
                out.reserveCapacity(levelVertices[li][ei].count)
                for v in levelVertices[li][ei] {
                    while j < parent.count, parent[j] != v { j += 1 }
                    guard j < parent.count else {
                        throw TVRError("level \(li) edge \(ei): vertices not nested in level \(li - 1)")
                    }
                    out.append(parentMap[j])
                    j += 1
                }
                m.append(out)
            }
            maps.append(m)
        }
        for (li, l) in levels.enumerated() {
            for ci in l.chunkRange {
                let c = chunks[ci]
                let i0 = maps[li][c.edge][c.firstVertex]
                guard abs(Double(roundHalfUp(cumulative[c.edge][i0] * 1000)) - Double(c.startMM)) <= 1 else {
                    throw TVRError("chunk \(ci): start_mm \(c.startMM) does not match the geometry")
                }
            }
        }

        // Routes (SPEC.md 4.6). Entry ranges, groups and first-entry gaps are checked on opening.
        for (ri, r) in routes.enumerated() {
            var previousEnd: Int?
            var total: UInt64 = 0
            for entry in entries(route: ri) {
                let e = edges[entry.edge]
                let (s, t) = entry.reversed ? (e.endNode, e.startNode) : (e.startNode, e.endNode)
                if let p = previousEnd, p != s, !entry.gapBefore { throw TVRError("route \(ri): entries do not connect") }
                previousEnd = t
                total &+= e.lengthMM
            }
            guard total == r.lengthMM else { throw TVRError("route \(ri): length_mm does not match its edges") }
            for (link, what) in [(\RouteRecord.alternateOf, "alternate_of"), (\RouteRecord.partOf, "part_of")] {
                var seen: Set<Int> = [ri]
                var k = ri
                while let next = routes[k][keyPath: link] {
                    guard !seen.contains(next) else { throw TVRError("route \(ri): \(what) cycle") }
                    seen.insert(next)
                    k = next
                }
            }
            if let parent = r.alternateOf, routes[parent].role == .group {
                warn("route \(ri): alternate of a group")
            }
        }
        return ValidationResult(vertices: levelVertices, levelZeroIndex: maps, cumulativeMeters: cumulative)
    }
}
