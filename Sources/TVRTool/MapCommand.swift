import Foundation
import UniversalTrailVector

/// `tvr map`: adds map layers to a .tvr file.
enum MapCommand {
    static let help = """
    tvr map FILE.tvr MANIFEST.json -o OUT.tvr [options]

    Adds map layers to a .tvr file, so that the map around the trail works
    offline: elevation, land cover, water, fire perimeters, roads, paths and
    points such as trailheads (SPEC.md 1.7). The manifest (JSON) lists the
    data sources with their licence and attribution, and the layers with their
    input files: ESRI ASCII grids (.asc) for elevation and land cover, GeoJSON
    for lines, areas and points. testdata/map-sample has an example.

    Where a path or road of the map meets or crosses the trail, the trail gets
    a junction node tagged junction=yes and branch=<path names> (SPEC.md 4.2),
    so that an app can announce it. Otherwise the trail stays unchanged. A map
    the file already has is replaced. The new file is read back and checked
    before it is written.

      -o, --output OUT.tvr   where to write (may be FILE.tvr itself).
                             "tvr map FILE.tvr MANIFEST.json OUT.tvr" works too.
      --junctions 25         a path end this close to the trail (meters) makes
                             a junction, as does a path that crosses it;
                             paths that mostly run along the trail are the
                             trail itself. 0 leaves the trail unchanged.
      --no-compression       store the tiles without zlib

    Exit status: 0 when the file was written, 1 when an input is invalid.
    """

    static func run(_ argv: [String], _ console: Console) throws -> Int32 {
        let args = try Arguments(argv, values: ["output", "junctions"], flags: ["no-compression"],
                                 aliases: ["o": "output"])
        let junctionMeters = try args.double("junctions", default: 25)
        guard junctionMeters >= 0, junctionMeters <= 500 else { throw UsageError("--junctions must be 0 to 500 meters") }
        var positional = args.positional
        var output = args.string("output")
        if output == nil, positional.count == 3 { output = positional.removeLast() }
        guard positional.count == 2 else { throw UsageError("name one .tvr file and one manifest") }
        guard let output else { throw UsageError("name the output file with -o") }
        let input = positional[0], manifest = positional[1]
        guard Path.fileExtension(input) == "tvr" else { throw UsageError("\(input) is not a .tvr file") }

        let source: Data
        do {
            source = try Data(contentsOf: URL(fileURLWithPath: input))
        } catch {
            console.error("\(input): \(Path.exists(input) ? "cannot read the file" : "no such file")")
            return 1
        }
        let trail = try TVRFile(data: source)
        _ = try trail.validate()

        var map = try MapData(manifest: URL(fileURLWithPath: manifest))
        map.compress = !args.flag("no-compression")
        // Junctions with the map's paths and roads become nodes of the trail.
        var trailData = source
        var junctions: [TrailJunction] = []
        if junctionMeters > 0 {
            let net = try TrailNetwork(file: trail)
            junctions = try net.addJunctions(map.sidePaths, within: junctionMeters)
            if !junctions.isEmpty { trailData = try net.serialize(options: trail.writeOptions) }
        }
        let data = try map.attach(to: trailData)

        // Read the result back before writing it.
        let file = try TVRFile(data: data)
        if let w = file.warnings.first(where: { $0.hasPrefix("map ignored") }) { throw TVRError(w) }
        _ = try file.validate()
        let layers = try file.validateMap()

        let url = URL(fileURLWithPath: output)
        let folder = url.deletingLastPathComponent()
        if !Path.isDirectory(folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try data.write(to: url, options: .atomic)

        let mapBytes = layers.reduce(0) { $0 + $1.bytes }
        console.print("\(output): \(Text.bytes(data.count)), map \(Text.bytes(mapBytes)) in "
            + "\(Text.plural(layers.count, "layer")) and \(Text.plural(file.map?.tiles.count ?? 0, "tile")) "
            + "(trail file \(Text.bytes(source.count)))")
        if !junctions.isEmpty {
            let named = junctions.filter { !$0.names.isEmpty }.count
            let split = junctions.filter(\.split).count
            console.print("  \(Text.plural(junctions.count, "junction")) with paths and roads of the map "
                + "(\(named) named, \(Text.plural(split, "new node")))")
        }
        for l in layers {
            console.print("  \(l.name): \(Text.bytes(l.bytes)), level 0: "
                + Text.plural(l.perLevel.first ?? 0, MapReports.isRaster(l.kind) ? "cell" : "feature"))
        }
        return 0
    }
}
