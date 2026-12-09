import Foundation
import UniversalTrailVector

/// The map layers of a file, as `tvr inspect` shows them.
struct MapReport: Codable {
    struct Source: Codable {
        var index: Int
        var name: String
        var license: String
        var attribution: String
        var date: String
        var url: String
    }

    struct Layer: Codable {
        var index: Int
        var name: String
        /// "elevation", "classes", "lines", "areas", "points", or "unknown N".
        var kind: String
        var source: Int?
        /// Level-0 cells per degree.
        var grid: Int
        /// Rasters: level-0 cell size north-south, meters.
        var cellM: Double?
        /// Elevation: step of the values, meters.
        var stepM: Double?
        /// Vectors: simplification tolerance per level, meters.
        var tolerancesM: [Double]?
        var levels: Int
        var classes: [String]
        var tiles: Int
        /// Payload in `MDAT`, and before compression.
        var bytes: Int
        var rawBytes: Int
        /// Cells with data (rasters) or features (vectors) per level; empty
        /// when the layer could not be decoded.
        var perLevel: [Int]
    }

    var sources: [Source]
    var layers: [Layer]
    /// All map sections together.
    var bytes: Int
}

enum MapReports {
    static func isRaster(_ kind: UInt32) -> Bool { MapLayerKind(rawValue: kind)?.isRaster ?? false }

    static func report(_ file: TVRFile, _ summaries: [TVRFile.MapLayerSummary]?) -> MapReport? {
        guard let map = file.map else { return nil }
        let sources = map.sources.enumerated().map { i, s in
            MapReport.Source(index: i, name: file.string(s.name), license: file.string(s.license),
                             attribution: file.string(s.attribution), date: file.string(s.date), url: file.string(s.url))
        }
        let layers = map.layers.enumerated().map { li, l -> MapReport.Layer in
            let kind = l.layerKind
            let tiles = l.tileRange.map { map.tiles[$0] }
            let classes = map.classes(layer: li).map { c -> String in
                let name = file.string(c.name)
                return name.isEmpty ? "\(c.code)" : "\(c.code) \(name)"
            }
            return MapReport.Layer(
                index: li, name: file.string(l.name), kind: kind?.name ?? "unknown \(l.kind)", source: l.source,
                grid: l.grid, cellM: kind?.isRaster == true ? rounded(110_946.26 / Double(l.grid), 2) : nil,
                stepM: kind == .elevation ? Double(l.valueUnitMM) / 1000 : nil,
                tolerancesM: kind.map { $0.isRaster } == false ? l.toleranceMM.prefix(l.levelCount).map { Double($0) / 1000 } : nil,
                levels: l.levelCount, classes: classes, tiles: l.tileCount,
                bytes: tiles.reduce(0) { $0 + $1.dataLength }, rawBytes: tiles.reduce(0) { $0 + $1.rawLength },
                perLevel: summaries?[li].perLevel ?? [])
        }
        let mapTypes = Set(["SRCS", "MLAY", "MCLS", "MTIL", "MDAT"])
        let bytes = file.sections.filter { mapTypes.contains($0.type) }.reduce(0) { $0 + $1.length }
        return MapReport(sources: sources, layers: layers, bytes: bytes)
    }

    private static func rounded(_ v: Double, _ digits: Int) -> Double {
        let f = pow(10, Double(digits))
        return (v * f).rounded() / f
    }

    static func render(_ m: MapReport, totalBytes: Int) -> [String] {
        var out: [String] = []
        out.append("")
        out.append("Map: \(Text.plural(m.layers.count, "layer")), \(Text.bytes(m.bytes)) "
            + "(\(Text.percent(Double(m.bytes), of: Double(totalBytes))) of the file)")
        var rows = [["#", "layer", "kind", "detail", "levels", "tiles", "level 0", "bytes", "source"]]
        for l in m.layers {
            var detail = ""
            if let c = l.cellM {
                detail = "\(Text.meters(c)) cells"
                if let s = l.stepM { detail += ", \(Text.meters(s)) steps" }
                if l.kind == "classes" { detail += ", \(Text.plural(l.classes.count, "class", "classes"))" }
            } else if let t = l.tolerancesM, l.kind != "points" {
                detail = t.map { Text.meters($0) }.joined(separator: " / ")
            }
            let unit = l.cellM != nil ? "cell" : "feature"
            rows.append(["\(l.index)", l.name, l.kind, detail, "\(l.levels)", Text.grouped(l.tiles),
                         l.perLevel.first.map { Text.plural($0, unit) } ?? "-", Text.bytes(l.bytes),
                         l.source.map(String.init) ?? "-"])
        }
        out += Text.table(rows, [.right, .left, .left, .left, .right, .right, .right, .right, .right])
        if !m.sources.isEmpty {
            out.append("")
            out.append("Map sources (apps show the attribution)")
            var srows = [["#", "source", "licence", "attribution", "date"]]
            for s in m.sources { srows.append(["\(s.index)", s.name, s.license, s.attribution, s.date]) }
            out += Text.table(srows, [.right, .left, .left, .left, .left])
        }
        return out
    }
}
