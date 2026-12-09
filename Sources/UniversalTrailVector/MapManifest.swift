import Foundation

// Map input files: a JSON manifest that names ESRI ASCII grids (rasters) and
// GeoJSON files (vectors). Same rules as `load_manifest` in
// tools/prototype/tvrmap.py, so both give the same file.

public extension MapData {
    /// Reads a map manifest and the files it names.
    ///
    /// ```json
    /// {"sources": [{"name": "USGS 3DEP", "license": "Public domain", "attribution": "USGS", "date": "2026", "url": "…"}],
    ///  "layers": [{"name": "Elevation", "kind": "elevation", "source": 0, "file": "elevation.asc",
    ///              "grid": 10800, "levels": 3, "unit_mm": 1000},
    ///             {"name": "Paths", "kind": "lines", "source": 0, "file": "paths.geojson", "grid": 2700,
    ///              "tolerances": [1, 10], "classes": [{"value": "path", "code": 201}]}]}
    /// ```
    ///
    /// Raster cells and features whose value is not among the layer's
    /// `classes` are left out. Vector layers may name `class_property`,
    /// `name_property`, `attribute_property`, `coarse_drop_classes` and
    /// `coarse_min_area_m2`.
    init(manifest url: URL) throws {
        self.init()
        let base = url.deletingLastPathComponent()
        let man = try JSONValue.read(url)
        for s in man["sources"]?.array ?? [] {
            guard let name = s["name"]?.string else { throw TVRError("\(url.path): source without a name") }
            addSource(Source(name: name, license: s["license"]?.string ?? "", attribution: s["attribution"]?.string ?? "",
                             date: s["date"]?.string ?? "", url: s["url"]?.string ?? ""))
        }
        guard let layers = man["layers"]?.array else { throw TVRError("\(url.path): no layers") }
        for lay in layers {
            guard let name = lay["name"]?.string, let kindName = lay["kind"]?.string,
                  let kind = MapLayerKind(name: kindName), let fileName = lay["file"]?.string,
                  let grid = lay["grid"]?.integer
            else { throw TVRError("\(url.path): a layer needs name, kind, file and grid") }
            let file = base.appendingPathComponent(fileName)
            let source = lay["source"]?.integer
            var classes: [Class] = []
            var index: [String: Int] = [:]
            for c in lay["classes"]?.array ?? [] {
                guard let key = c["value"]?.classKey, let code = c["code"]?.integer, let code32 = UInt32(exactly: code) else {
                    throw TVRError("layer \(name): a class needs value and code")
                }
                index[key] = classes.count
                let cname = c["name"]?.string ?? ""
                classes.append(Class(code: code32, name: cname.isEmpty ? MapFormat.classNames[code32] ?? "" : cname,
                                     sourceCode: c["source_code"]?.pythonString ?? ""))
            }
            if kind.isRaster {
                let grid0 = try ASCIIGrid(file)
                let (column, row) = try grid0.origin(grid: grid, path: file.path)
                let unit = lay["unit_mm"]?.integer ?? 1000
                var values = [Int32](repeating: 0, count: grid0.values.count)
                var hasData = [Bool](repeating: false, count: grid0.values.count)
                for (k, v) in grid0.values.enumerated() {
                    guard let v else { continue }
                    if kind == .elevation {
                        guard let e = Int32(exactly: roundHalfUp(v * 1000 / Double(unit))) else {
                            throw TVRError("\(file.path): elevation \(v) out of range")
                        }
                        values[k] = e
                        hasData[k] = true
                    } else if let c = index[JSONValue.classKey(v)] {
                        values[k] = Int32(c)
                        hasData[k] = true
                    }
                }
                guard let unit32 = Int32(exactly: unit) else { throw TVRError("layer \(name): bad unit_mm") }
                try addRaster(name: name, kind: kind, grid: grid,
                              raster: Raster(column: column, row: row, columns: grid0.columns, rows: grid0.rows,
                                             values: values, hasData: hasData),
                              source: source, classes: classes, valueUnitMM: unit32, levels: lay["levels"]?.integer ?? 1)
            } else {
                let features = try Self.readGeoJSON(file, kind: kind, layer: lay, index: index)
                let drop = Set((lay["coarse_drop_classes"]?.array ?? []).compactMap { $0.classKey.flatMap { index[$0] } })
                let minArea = lay["coarse_min_area_m2"]?.number ?? 0
                let keep: (Int, Feature) -> Bool = { _, f in
                    if drop.contains(f.classIndex) { return false }
                    return !(kind == .areas && minArea > 0 && (f.parts.first.map(MapData.area) ?? 0) < minArea)
                }
                let tolerances = try (lay["tolerances"]?.array ?? [.double(0)]).map { t -> Double in
                    guard let v = t.number else { throw TVRError("layer \(name): tolerances must be numbers") }
                    return v
                }
                try addVectors(name: name, kind: kind, grid: grid, classes: classes, features: features, source: source,
                               tolerances: tolerances, keep: keep)
            }
        }
    }

    internal static func readGeoJSON(_ url: URL, kind: MapLayerKind, layer: JSONValue,
                                     index: [String: Int]) throws -> [Feature] {
        let doc = try JSONValue.read(url)
        let features = doc["type"]?.string == "FeatureCollection" ? doc["features"]?.array ?? [] : [doc]
        let classProperty = layer["class_property"]?.string ?? "class"
        let nameProperty = layer["name_property"]?.string ?? "name"
        let attributeProperty = layer["attribute_property"]?.string
        var out: [Feature] = []
        for f in features {
            let props = f["properties"]
            guard let key = props?[classProperty]?.classKey, let c = index[key] else { continue }
            let name = props?[nameProperty]?.string ?? ""
            var attribute: UInt32 = 0
            if let p = attributeProperty, let v = props?[p], let a = v.attributeValue {
                guard let a32 = UInt32(exactly: a) else { throw TVRError("\(url.path): attribute \(a) out of range") }
                attribute = a32
            }
            let g = f["geometry"]
            let type = g?["type"]?.string ?? ""
            let co = g?["coordinates"]
            func point(_ v: JSONValue) throws -> (longitude: Double, latitude: Double) {
                guard let a = v.array, a.count >= 2, let lon = a[0].number, let lat = a[1].number else {
                    throw TVRError("\(url.path): bad coordinates")
                }
                return (lon, lat)
            }
            func line(_ v: JSONValue?) throws -> [(longitude: Double, latitude: Double)] {
                try (v?.array ?? []).map(point)
            }
            func add(_ parts: [[(longitude: Double, latitude: Double)]]) {
                out.append(Feature(classIndex: c, name: name, attribute: attribute, parts: parts))
            }
            switch (kind, type) {
            case (.lines, "LineString"):
                let l = try line(co)
                add([l])
            case (.lines, "MultiLineString"), (.areas, "Polygon"):
                let parts = try (co?.array ?? []).map { try line($0) }
                add(parts)
            case (.areas, "MultiPolygon"):
                for polygon in co?.array ?? [] {
                    let rings = try (polygon.array ?? []).map { try line($0) }
                    add(rings)
                }
            case (.points, "Point"):
                if let co {
                    let p = try point(co)
                    add([[p]])
                }
            case (.points, "MultiPoint"):
                for v in co?.array ?? [] {
                    let p = try point(v)
                    add([[p]])
                }
            default:
                continue
            }
        }
        return out
    }
}

// MARK: - ESRI ASCII grid

struct ASCIIGrid {
    var header: [String: Double] = [:]
    var columns = 0
    var rows = 0
    /// Row by row from north to south; nil for NODATA_value.
    var values: [Double?] = []

    init(_ url: URL) throws {
        let data = try Data(contentsOf: url)
        var tokens: [String] = []
        var current: [UInt8] = []
        for b in data {
            if b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 {
                if !current.isEmpty {
                    tokens.append(String(decoding: current, as: UTF8.self))
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(b)
            }
        }
        if !current.isEmpty { tokens.append(String(decoding: current, as: UTF8.self)) }
        var pos = 0
        while pos + 1 < tokens.count, Double(tokens[pos]) == nil {
            guard let v = Double(tokens[pos + 1]) else { throw TVRError("\(url.path): bad header value \(tokens[pos + 1])") }
            header[tokens[pos].lowercased()] = v
            pos += 2
        }
        guard let nc = header["ncols"], let nr = header["nrows"], let c = Int(exactly: nc), let r = Int(exactly: nr),
              c > 0, r > 0
        else { throw TVRError("\(url.path): ncols and nrows missing") }
        columns = c
        rows = r
        guard tokens.count - pos == c * r else {
            throw TVRError("\(url.path): \(tokens.count - pos) values for \(c) x \(r) cells")
        }
        let nodata = header["nodata_value"]
        values.reserveCapacity(c * r)
        for t in tokens[pos...] {
            guard let x = Double(t) else { throw TVRError("\(url.path): bad value \(t)") }
            values.append(nodata != nil && x == nodata! ? nil : x)
        }
    }

    /// Column and row of the north-west cell on a map grid of `grid` cells per degree.
    func origin(grid: Int, path: String) throws -> (column: Int, row: Int) {
        if header["xllcenter"] != nil || header["yllcenter"] != nil {
            throw TVRError("\(path): use xllcorner and yllcorner")
        }
        guard let size = header["cellsize"], let x = header["xllcorner"], let y = header["yllcorner"] else {
            throw TVRError("\(path): cellsize, xllcorner and yllcorner missing")
        }
        let g = Double(grid)
        guard abs(size * g - 1) <= 1e-6 else { throw TVRError("\(path): cell size \(size) is not 1/\(grid) degree") }
        let col = (x + 180) * g
        let row = (90 - y) * g - Double(rows)
        let c = roundHalfUp(col), r = roundHalfUp(row)
        guard abs(col - Double(c)) <= 1e-3, abs(row - Double(r)) <= 1e-3 else {
            throw TVRError("\(path): corner is not on the 1/\(grid) degree grid")
        }
        return (Int(c), Int(r))
    }
}

// MARK: - JSON values

/// A JSON value that keeps integers apart from other numbers, like Python's json.
enum JSONValue: Decodable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    static func read(_ url: URL) throws -> JSONValue {
        let data = try Data(contentsOf: url)
        do {
            return try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw TVRError("\(url.path): not valid JSON")
        }
    }

    subscript(_ key: String) -> JSONValue? {
        if case let .object(o) = self { return o[key] }
        return nil
    }

    var array: [JSONValue]? {
        if case let .array(a) = self { return a }
        return nil
    }

    var string: String? {
        if case let .string(s) = self { return s }
        return nil
    }

    var number: Double? {
        switch self {
        case let .int(i): return Double(i)
        case let .double(d): return d
        default: return nil
        }
    }

    var integer: Int? {
        switch self {
        case let .int(i): return i
        case let .double(d): return d.rounded(.towardZero) == d ? Int(exactly: d) : nil
        case let .string(s): return Int(s)
        default: return nil
        }
    }

    /// `int(value or 0)` in Python: numbers are cut toward zero.
    var attributeValue: Int? {
        switch self {
        case let .int(i): return i
        case let .double(d): return d.isFinite ? Int(d.rounded(.towardZero)) : nil
        case let .string(s): return s.isEmpty ? 0 : Int(s.trimmingCharacters(in: .whitespaces))
        case .null: return 0
        case let .bool(b): return b ? 1 : 0
        default: return nil
        }
    }

    /// Python's `str()` of a scalar.
    var pythonString: String? {
        switch self {
        case let .string(s): return s
        case let .int(i): return String(i)
        case let .double(d): return "\(d)"
        case let .bool(b): return b ? "True" : "False"
        default: return nil
        }
    }

    /// The key a class value is matched by: integral numbers as integers,
    /// so that 7011 in the manifest matches 7011.0 in a grid.
    var classKey: String? {
        switch self {
        case let .double(d): return JSONValue.classKey(d)
        case .null, .array, .object: return nil
        default: return pythonString
        }
    }

    static func classKey(_ d: Double) -> String {
        if d.rounded(.towardZero) == d, let i = Int(exactly: d) { return String(i) }
        return "\(d)"
    }
}
