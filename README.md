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
- [tools/prototype](tools/prototype): a Python prototype (converter, validator,
  GPX export) used to check the specification. Not the reference
  implementation; that will be a Swift package.
- [testdata](testdata): test track and converted file.

## Prototype

Requires Python 3.9 or newer, no dependencies.

```sh
# GPX to .tvr
python3 tools/prototype/tvr.py convert testdata/teton-crest-trail.gpx out.tvr

# validate and describe a file, optionally measure deviation from the source
python3 tools/prototype/tvr.py info out.tvr --compare testdata/teton-crest-trail.gpx

# .tvr back to GPX (level 0 = full detail)
python3 tools/prototype/tvr.py togpx out.tvr out.gpx --level 0

# tests
python3 tools/prototype/test_tvr.py
```

## Roadmap

1. Format specification (this draft)
2. Swift package: read, write, convert from GPX
3. Command-line tool: convert and inspect
4. macOS editor: view, edit and export trails

## Kurzfassung (Deutsch)

Universal Trail Vector ist ein kompaktes Dateiformat für Wanderwege, von der
Tageswanderung bis zum 5.000 km langen Fernwanderweg mit Abzweigungen und
Alternativrouten. Die Geometrie wird als ganzzahlige Vektoren mit Ankerpunkten
gespeichert, in Abschnitte geteilt und in mehreren Detailstufen abgelegt, damit
eine App den ganzen Trail auf einmal zeigen und nur die Umgebung in voller
Auflösung laden kann.

## License

Code and specification: [Apache License 2.0](LICENSE).
Test data: see [testdata/README.md](testdata/README.md).
