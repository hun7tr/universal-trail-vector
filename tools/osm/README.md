# OpenStreetMap routes to `.tvr`

Tools to turn a hiking route from OpenStreetMap (OSM), including its alternates,
into a `.tvr` trail network, and to measure the result. Used to test the format
with the Continental Divide Trail (CDT).

| File | Purpose |
|------|---------|
| `osm2tvr.py` | Converts OSM route relations (Overpass JSON) to `.tvr`. |
| `dem.py` | Adds elevation from SRTM-style `.hgt` tiles (AWS Terrain Tiles, cached). |
| `measure.py` | Size per section and level, deviation from the source, network shape, GPX/GeoJSON comparison. |
| `test_osm2tvr.py` | Tests on a small hand-made extract: junctions mid-way, gaps, ordering, attribution. |

Python 3 only, no packages needed. `osm2tvr.py` uses the prototype writer in
`tools/prototype`.

## Usage

1. Get the data with an Overpass query, for example on
   [overpass-turbo.eu](https://overpass-turbo.eu) (Export, "raw OSM data") or with
   `curl --data-urlencode data@query.overpassql https://overpass-api.de/api/interpreter`:

   ```
   [out:json][timeout:600];
   relation(id:921198,8065438);   // CDT superroute, CDT alternates
   (._; >>;);
   out body;
   ```

2. Convert:

   ```sh
   python3 tools/osm/osm2tvr.py cdt.osm.json cdt.tvr \
       --main 921198 --alternates 8065438 \
       --dem ~/.cache/tvr-dem --max-gap 500 \
       --report cdt-report.json --dump-source cdt-source.json
   ```

   - `--main`: a superroute whose member relations are consecutive sections. They are
     joined into one main route, oriented south to north.
   - `--alternates`: a relation that collects alternates (it may contain collections per
     region). Every relation below it with ways becomes an alternate; relations whose
     name matches `--exclude` are skipped (default: old routes).
   - `--dem DIR`: sample elevation for every point; tiles are downloaded once into DIR.
   - `--max-gap M`: OSM routes often have small gaps (a missing connector way, a town
     street). Gaps up to M meters are closed with a straight edge tagged `gap=yes`;
     larger ones split the route into parts ("part 2 of 5"), because SPEC 0.1 requires
     every route to be connected.
   - `--levels`, `--simplify`, `--precision`: as in the prototype.

3. Measure:

   ```sh
   python3 tools/osm/measure.py cdt.tvr cdt-source.json
   ```

## How the network is built

- Ways of a route are chained end to end by shared OSM nodes; member order only breaks
  ties at junctions. Section order is restored the same way, so badly sorted relations
  still work.
- The network is the union of all used ways. A network node is placed where the trail
  branches (also in the middle of an OSM way), where it ends, and where the set of
  routes using it changes. Everything between two network nodes becomes one edge, however
  many OSM ways it consists of: the 2,374 CDT ways become 195 edges.
- Each alternate points (`alternate_of`) to the main route if one of its ends is on it,
  otherwise to another part of the same alternate it branches off from, otherwise to the
  nearest part of the main route.

## Results for the CDT (2026-12-08)

Data: OSM planet of 2026-11-30, relations 921198 and 8065438, old routes excluded;
2,374 ways, 190,363 points. Elevation from AWS Terrain Tiles (1 arc-second).
Main route 4,833 km (OSM tags the superroute `distance=4988` and `note=incomplete`),
network 6,005 km of edges, total ascent of the main route 137 km.

| Settings (p = 5, q = 0, gaps ≤ 500 m bridged)        | File size | Max. deviation (h / v) |
|------------------------------------------------------|----------:|------------------------|
| Same routes as GPX (all points, 7 decimals)          | 13.2 MB (gzip 2.1 MB) | – |
| Same routes as GeoJSON                               | 6.2 MB (gzip 2.0 MB)  | – |
| All points, levels 160/640/2,560 m                   | 719 KB    | 0.7 m / 0.9 m |
| 1 m, default levels 10/40/160/640/2,560 m            | 889 KB    | 1.6 m / 1.5 m |
| 1 m, levels 40/160/640/2,560 m                       | 692 KB    | 1.6 m / 1.5 m |
| 1 m, levels 160/640/2,560 m                          | 601 KB    | 1.6 m / 1.5 m |
| 1 m, level 0 only                                    | 525 KB    | 1.6 m / 1.5 m |
| 2 m, levels 160/640/2,560 m                          | 504 KB    | 2.6 m / 2.5 m |
| 5 m, levels 160/640/2,560 m                          | 382 KB    | 5.6 m / 5.3 m |
| 1 m, `p = 6`, levels 160/640/2,560 m                 | 812 KB    | 1.1 m / 1.5 m |

Per level with 1 m and default levels (195 edges):

| Level | Vertices | Payload | Chunk records | Share of the records |
|------:|---------:|--------:|--------------:|---------------------:|
| 1 m      | 151,197 | 477 KB | 19.7 KB |  4 % |
| 10 m     |  47,320 | 183 KB | 14.2 KB |  7 % |
| 40 m     |  17,290 |  79 KB | 12.9 KB | 14 % |
| 160 m    |   5,495 |  27 KB | 12.5 KB | 32 % |
| 640 m    |   1,684 |   8 KB | 12.5 KB | 60 % |
| 2,560 m  |     691 |   3 KB | 12.5 KB | 81 % |

Network shape: 160 nodes, 84 junctions (3 or more edges), 31 dead ends, one connected
piece. Of 43 alternates (or alternate parts), 7 reach their parent at both ends, 33 at
one end and 3 at neither; most one-ended ones are alternative termini (Chief Mountain,
Antelope Wells, Columbus) or pieces of an alternate split at a gap.

Other measurements: elevation (`dz`) is 32 % of the level-0 payload; gzip shrinks
`GEOM` to 79 % (deflate per chunk: 81 %); quantizing to the 1.1 m grid makes the main
route 1 km longer than the OSM line, 1 m simplification brings it back to +0.1 km, 2 m
makes it 3.6 km shorter and 5 m 19 km shorter.

## Data license

OSM data is © OpenStreetMap contributors and available under the
[ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/). `osm2tvr.py` writes the
attribution and license into the file tags (SPEC 4.2). Files made from OSM data fall
under the ODbL, not under the Apache License of this repository. Elevation: AWS Terrain
Tiles (Mapzen), containing 3DEP, SRTM and GMTED2010 data courtesy of the U.S. Geological
Survey.

The CDT files are not in this repository because of their size; `osm2tvr.py` recreates
them from an Overpass export.
