# Universal Trail Vector (`.tvr`)

A compact, fast file format for hiking trails, from a day hike to a 5,000 km
long-distance trail with branches and alternates. Built for navigation apps on
iOS and macOS, open source and community driven.

- **Small:** geometry is stored as integer vectors on a fixed grid. A 57 km test
  track shrinks from 301 KB (GPX) to 12.9 KB, including all levels of detail.
- **Fast:** fixed-size tables that can be used straight from a memory-mapped
  file, and geometry in chunks, so an app decodes only what it shows.
- **Any scale:** precomputed levels of detail let an app draw a whole
  long-distance trail at once and load full detail only around the user.
- **Networks, not just lines:** nodes, edges and routes store alternates and
  equal-ranking splits without forcing a hierarchy.
- **Ready for more:** every point on the trail has a stable position (edge +
  distance) for waypoints and community content in later versions.

**Status:** draft 0.1. The format may still change incompatibly.

## Documents

- [SPEC.md](SPEC.md): the format specification.
- [Sources/UniversalTrailVector](Sources/UniversalTrailVector): the reference
  implementation, a Swift package for iOS, macOS and Linux (read, write,
  validate, convert from and to GPX, "where am I on the trail").
- [Sources/tvr](Sources/tvr): the `tvr` command-line tool.
- [tools/prototype](tools/prototype): a Python prototype used to check the
  specification. It writes byte-for-byte the same files as the Swift package.
- [testdata](testdata): test track and converted file.

## Swift package

Requires Swift 5.9 or newer (macOS 13, iOS 16, or Linux). No dependencies.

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
```

## Command-line tool

```sh
swift build -c release
.build/release/tvr convert testdata/teton-crest-trail.gpx out.tvr   # GPX to .tvr
.build/release/tvr info out.tvr                                      # validate and describe
.build/release/tvr togpx out.tvr out.gpx --level 0                   # .tvr to GPX
.build/release/tvr bench out.tvr --gpx testdata/teton-crest-trail.gpx  # measure
.build/release/tvr synth testdata/teton-crest-trail.gpx long.tvr --copies 87  # 5,000 km test trail
swift test
```

`convert` options: `--precision 5` (grid 10^-5 degrees, about 1 m),
`--elevation-precision 0` (1 m), `--simplify 1` (meters, 0 keeps every
point), `--levels 10,40,160,640,2560` (levels of detail in meters),
`--chunk 1024` (vertices per chunk).

## Performance

Measured in CI with `tvr bench` (release build) on a synthetic long-distance
trail: 87 shifted copies of the Teton test track chained into a 4,619 km route,
plus 9 alternates, 5,100 km of trail in all. As GPX it has 237,510 points and
16.78 MB; as `.tvr` (default settings, 1 m grid, levels of detail included)
967.5 KB.

| Task | Apple M1, 8 GB (macOS 27.2) | GitHub Linux runner (x86_64) |
|---|---:|---:|
| Open file, check all checksums | 2.5 ms | 2.2 ms |
| Open file, skip checksums | 0.05 ms | 0.06 ms |
| Decode full detail, 197,076 vertices | 0.92 ms | 1.4 ms |
| Decode overview level, 340 vertices | 0.009 ms | 0.005 ms |
| "Where am I on the trail?" | 27 µs | 49 µs |
| For comparison: parse the GPX | 752 ms | 1,157 ms |

Mac: Swift 6.4.2 (Xcode 27.2), median of three runs. Nearly all of the
opening time is the CRC-32 check of the whole file; an app can check a file
once when it is imported and open it without the check afterwards.

## Python prototype

Requires Python 3.9 or newer, no dependencies.

```sh
python3 tools/prototype/tvr.py convert testdata/teton-crest-trail.gpx out.tvr
python3 tools/prototype/tvr.py info out.tvr --compare testdata/teton-crest-trail.gpx
python3 tools/prototype/tvr.py togpx out.tvr out.gpx --level 0
python3 tools/prototype/test_tvr.py
```

## Roadmap

1. Format specification: draft 0.1 done, open for review
2. Swift package: read, write, convert from and to GPX: done
3. Command-line tool: convert, inspect, measure: first version done
4. macOS editor: view, edit and export trails: next

## Kurzfassung (Deutsch)

Universal Trail Vector ist ein kompaktes Dateiformat für Wanderwege, von der
Tageswanderung bis zum 5.000 km langen Fernwanderweg mit Abzweigungen und
Alternativrouten. Die Geometrie wird als ganzzahlige Vektoren mit Ankerpunkten
gespeichert, in Abschnitte geteilt und in mehreren Detailstufen abgelegt, damit
eine App den ganzen Trail auf einmal zeigen und nur die Umgebung in voller
Auflösung laden kann. Die Referenzimplementierung ist ein Swift-Paket für iOS,
macOS und Linux mit GPX-Konverter und dem Kommandozeilen-Tool `tvr`.

## License

Code and specification: [Apache License 2.0](LICENSE).
Test data: see [testdata/README.md](testdata/README.md).
