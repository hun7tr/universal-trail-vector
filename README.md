# Universal Trail Vector (`.tvr`)

A compact, fast file format for hiking trails, from a day hike to a 5,000 km
long-distance trail with branches and alternates. Built for navigation apps on
iOS and macOS, open source and community driven.

- **Small:** geometry is stored as integer vectors on a fixed grid. A 57 km test
  track shrinks from 301 KB (GPX) to 9.3 KB, including all levels of detail; the
  4,833 km Continental Divide Trail with its 33 alternates takes 601 KB.
- **Fast:** fixed-size tables that can be used straight from a memory-mapped
  file, and geometry in chunks, so an app decodes only what it shows.
- **Any scale:** precomputed levels of detail let an app draw a whole
  long-distance trail at once and load full detail only around the user.
- **Networks, not just lines:** nodes, edges and routes store alternates and
  equal-ranking splits without forcing a hierarchy. Routes can say what they
  are (main route, detour, alternate start or end, access trail, section,
  group) and can contain gaps where the source data has holes.
- **Map included, if you want:** optional map layers around the trail work
  offline: elevation, land cover with forest types, water, past fire
  perimeters, roads, surrounding paths and points such as trailheads, each with
  its source, licence and attribution. The Teton test trail with every layer
  for 1 km on each side is 555 KB.
- **Ready for more:** every point on the trail has a stable position (edge +
  distance) for waypoints and community content in later versions.

**Status:** draft 0.2. The format may still change incompatibly.

## Documents

- [SPEC.md](SPEC.md): the format specification.
- [Sources/UniversalTrailVector](Sources/UniversalTrailVector): the reference
  implementation, a Swift package for iOS, macOS and Linux (read, write,
  validate, convert from and to GPX, "where am I on the trail", map layers).
- [Sources/tvr](Sources/tvr): the `tvr` command-line tool.
- [tools/prototype](tools/prototype): a Python prototype used to check the
  specification. It writes byte-for-byte the same files as the Swift package.
- [testdata](testdata): test track, converted file, the same with map layers,
  and a small map sample with its input files.

## Swift package

Requires Swift 5.9 or newer (macOS 13, iOS 16, or Linux). No dependencies
besides zlib, which is part of macOS and iOS (on Linux: the `zlib1g-dev`
package, already in the official Swift images).

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/hun7tr/universal-trail-vector.git", branch: "main"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        // The package identity is the last part of the URL (or the folder name
        // for a local path), not the product name.
        .product(name: "UniversalTrailVector", package: "universal-trail-vector"),
    ]),
]
```

```swift
import UniversalTrailVector

// GPX to .tvr
let gpx = try GPXDocument(contentsOf: URL(fileURLWithPath: "trail.gpx"))
let (network, warnings) = try TrailNetwork.fromGPX(gpx)
try network.write(to: URL(fileURLWithPath: "trail.tvr"))

// Save a network as an editor does: given ids are kept (SPEC.md 8.3),
// nothing is simplified, and problems such as routes that do not connect
// are thrown as readable errors
let net = try TrailNetwork()
let a = try net.addNode((-110.800, 43.600, 2050), id: 0x51A7)
let b = try net.addNode((-110.790, 43.620, 2400), id: 0x51A8)
let climb = try net.addEdge([(-110.800, 43.600, 2050), (-110.795, 43.610, 2210), (-110.790, 43.620, 2400)],
                            from: a, to: b, name: "Climb", id: 0xC11B)
net.addRoute(name: "Main", entries: [RouteEntry(edge: climb)])
try net.write(to: URL(fileURLWithPath: "edited.tvr"))

// Open a file (memory-mapped, tables checked) and draw the whole trail
// at a level whose deviation is at most the size of one screen point
let file = try TVRFile(contentsOf: URL(fileURLWithPath: "trail.tvr"))
let level = file.level(forTolerance: metersPerScreenPoint)
for edge in file.edges.indices {
    let line = try file.vertices(edge: edge, level: level).map(file.degrees)
}

// Full detail only around the user
let nearby = file.box(longitude: lon, latitude: lat, radius: 5_000)
for chunk in file.chunkIndices(level: 0, intersecting: nearby) {
    let points = try file.decodeChunk(chunk)
}

// Where am I on the trail? Edge, meters along it, meters off the trail
if let here = try file.nearestPosition(longitude: lon, latitude: lat) {
    let kilometer = file.routeDistances(route: 0, to: here).first.map { $0 / 1000 }
}

// Map layers (SPEC.md 1.7): tiles of the visible area, decoded on demand
if let map = file.map {
    for (i, layer) in map.layers.enumerated() {
        for tile in file.mapTiles(layer: i, level: 0, intersecting: visibleArea) {
            if layer.layerKind?.isRaster == true {
                let cells = try file.decodeRasterTile(tile)    // elevation or class per cell
            } else {
                let features = try file.decodeVectorTile(tile) // lines, areas or points
            }
        }
        let attribution = file.mapSource(layer: i).map { file.string($0.attribution) }
    }
}

// Add map layers to a file
var map = MapData()
let osm = map.addSource(.init(name: "OpenStreetMap", license: "ODbL 1.0",
                              attribution: "© OpenStreetMap contributors"))
try map.addVectors(name: "Paths", kind: .lines, grid: 2700, classes: [.init(code: 201, name: "trail")],
                   features: [.init(classIndex: 0, name: "Death Canyon Trail", parts: [pathPoints])],
                   source: osm, tolerances: [1, 10])
try map.attach(to: Data(contentsOf: trailURL)).write(to: outputURL)
```

## Command-line tool

```sh
swift build -c release
cp .build/release/tvr /usr/local/bin/     # optional: call it as plain "tvr"

tvr convert trail.gpx                     # writes trail.tvr next to trail.gpx
tvr convert trail.gpx -o other-name.tvr   # or choose the output file
tvr convert gpx-folder --out-dir tvr      # every GPX file in a folder, in parallel
tvr convert trail.tvr --level 2           # back to GPX, with less detail
tvr inspect trail.tvr                     # check and describe a file
tvr inspect trail.tvr --json              # the same for scripts
tvr inspect trail.gpx                     # tracks of a GPX file and what it would become
tvr map trail.tvr map.json -o out.tvr     # add map layers described by map.json
tvr bench trail.tvr --gpx trail.gpx       # measure reading speed
tvr synth testdata/teton-crest-trail.gpx long.tvr --copies 87  # 5,000 km test trail
tvr help convert                          # all options of a command
```

**convert** turns GPX into `.tvr` and `.tvr` into GPX; the file extension
decides the direction. It takes any number of files and folders (a folder
converts every GPX file in it and its sub-folders, `--to gpx` every `.tvr`
file) and converts several files at the same time (`--jobs`). Each output
gets the name of its input and goes next to it, or into `--out-dir`, keeping
sub-folders. Every `.tvr` file is read back and checked against the
specification before it is written, and one broken file does not stop the
others. GPX has no junctions: a side trail or an alternate is a track of its own
that starts next to another track, crosses it or follows it for a while.
`convert` joins such tracks within `--snap 10` meters: a track end next to
another track (or a distant part of its own track) is moved onto it and that
track is split there; tracks that cross get a junction where they cross; and
where a track runs along another one for 50 m or more, that stretch is stored
only once and the junctions go where the tracks come together and part. A
track that comes back the way it went (an out-and-back side trip, the stick of
a lollipop loop, 100 m or more) gets a spur. Two noisy recordings of one trail
become one edge, not a string of junctions. `--snap 0` joins only ends on
exactly the same point. Options for GPX to `.tvr`:
`--precision 5` (grid 10^-5 degrees, about 1 m), `--elevation-precision 0`
(1 m), `--simplify 1` (meters, 0 keeps every point), `--levels 160,640,2560` (levels of detail in meters, `none` for
full detail only), `--chunk 1024` (vertices per chunk). For `.tvr` to GPX:
`--level N` or `--tolerance METERS`. The older forms
`tvr convert IN.gpx OUT.tvr` and `tvr togpx IN.tvr OUT.gpx` still work.

**inspect** (also `info`) checks `.tvr` files and shows grid, elevation range,
extent and point spacing; the network with its junctions (nodes where three or
more edges meet), open ends and whether everything is connected; every route
with length, ascent and descent, alternates and the junctions it passes; a
list of junctions with position and the routes that meet there; the levels of
detail with vertices and bytes; and the sections. `--all` lists every route
and junction, `--edges` adds the edges, `--json` prints the same as JSON. For
a GPX file it lists the tracks and shows what a conversion with default
settings would give, including junctions and connected pieces, without
writing a file. For a file with map layers it lists every layer (kind, cell
size or tolerances, tiles, cells or features, bytes) and the sources with
their licence and attribution, and decodes every tile to check it.

**map** adds map layers to a `.tvr` file, or replaces the ones it has. A JSON
manifest lists the sources (name, licence, attribution, date, URL) and the
layers with their input files: ESRI ASCII grids for elevation and land cover,
GeoJSON for lines, areas and points, each class mapped to a code of SPEC.md
Appendix A. See [testdata/map-sample](testdata/map-sample) for a complete
example. The trail is copied unchanged and the new file is read back and
checked before it is written. `--no-compression` stores the tiles without
zlib.

Exit status: 0 when everything worked, 1 when a file failed or is invalid,
2 when the arguments are wrong.

## Performance

Measured in CI with `tvr bench` (release build) on a synthetic long-distance
trail: 87 shifted copies of the Teton test track chained into a 4,619 km route,
plus 9 alternates, 5,100 km of trail in all. As GPX it has 237,510 points and
16.78 MB; as `.tvr` (default settings, 1 m grid, levels of detail included)
681.0 KB (967.5 KB with the five levels of format 0.1).

| Task | Apple M1, 8 GB (macOS 27.2) | GitHub Linux runner (x86_64) |
|---|---:|---:|
| Open file, check all checksums | 2.5 ms | 1.5 ms |
| Open file, skip checksums | 0.05 ms | 0.04 ms |
| Decode full detail, 197,076 vertices | 0.92 ms | 1.3 ms |
| Decode overview level, 340 vertices | 0.009 ms | 0.007 ms |
| "Where am I on the trail?" | 27 µs | 35 µs |
| For comparison: parse the GPX | 752 ms | 1,040 ms |

Mac: Swift 6.4.2 (Xcode 27.2), median of three runs, measured on the 0.1 file
(967.5 KB); Linux: one run on the 0.2 file. Nearly all of the opening time is
the CRC-32 check of the whole file, so it shrinks with the file; an app can
check a file once when it is imported and open it without the check
afterwards.

## Python prototype

Requires Python 3.9 or newer, no dependencies.

```sh
python3 tools/prototype/tvr.py convert testdata/teton-crest-trail.gpx out.tvr
python3 tools/prototype/tvr.py info out.tvr --compare testdata/teton-crest-trail.gpx
python3 tools/prototype/tvr.py togpx out.tvr out.gpx --level 0
python3 tools/prototype/tvr.py map out.tvr testdata/map-sample/manifest.json out-map.tvr
python3 tools/prototype/test_tvr.py
python3 tools/prototype/test_tvrmap.py
```

## Roadmap

1. Format specification: draft 0.2 done (gaps in routes, route roles and groups, fewer levels of detail after the test with the real Continental Divide Trail), open for review
2. Swift package: read, write, convert from and to GPX: done
3. Command-line tool: batch convert in both directions, inspect with network report and JSON: done
4. macOS editor: view, edit and export trails: done (apps/TrailEditor)
5. Map layers around the trail (elevation, land cover, water, fire perimeters,
   roads, paths, points) in the specification, the Swift package and the
   tool: done; junctions with surrounding paths as trail nodes: next

## Kurzfassung (Deutsch)

Universal Trail Vector ist ein kompaktes Dateiformat für Wanderwege, von der
Tageswanderung bis zum 5.000 km langen Fernwanderweg mit Abzweigungen und
Alternativrouten. Die Geometrie wird als ganzzahlige Vektoren mit Ankerpunkten
gespeichert, in Abschnitte geteilt und in mehreren Detailstufen abgelegt, damit
eine App den ganzen Trail auf einmal zeigen und nur die Umgebung in voller
Auflösung laden kann. Die Referenzimplementierung ist ein Swift-Paket für iOS,
macOS und Linux mit GPX-Konverter und dem Kommandozeilen-Tool `tvr`.
Optional enthält eine Datei auch die Grundkarte um den Weg herum (Höhendaten,
Wald und Waldtyp, Gewässer, frühere Waldbrände, Straßen, umliegende Wege,
Trailheads), damit sie ganz offline nutzbar ist; der Teton-Testweg mit allen
Ebenen für 1 km zu beiden Seiten hat 555 KB.

## License

Code and specification: [Apache License 2.0](LICENSE).
Test data: see [testdata/README.md](testdata/README.md).
