# Universal Trail Vector (`.tvr`) — Format Specification

**Version 0.2 (draft)** · Status: work in progress, no compatibility guarantees before 1.0

Universal Trail Vector is a compact binary file format for hiking trail
geometry: from a day hike to a 5,000 km long-distance trail with branches and
alternates. It is designed to be

- **small**: the geometry is stored as integer vectors (deltas) on a fixed grid,
  not as absolute coordinates;
- **fast**: all tables have fixed-size, 8-byte aligned records that can be used
  directly from a memory-mapped file, and the geometry is split into chunks so a
  reader decodes only what it needs;
- **viewable at any scale**: precomputed levels of detail (LOD) let an app draw
  an entire long-distance trail at once and load full detail only around the
  user or the area being planned;
- **a stable base for later layers**: every point on the trail has a
  well-defined, reproducible position (edge + distance), so waypoints and
  community content can be attached later;
- **extensible**: new section types can be added without breaking existing
  readers.

The key words MUST, MUST NOT, SHOULD, SHOULD NOT and MAY are to be interpreted
as described in RFC 2119. Sections marked *informative* are not normative.

---

## 1. Concepts

### 1.1 Network: nodes, edges, routes

A `.tvr` file describes a **trail network**, not just a single line.

- A **node** is a point where something starts, ends or branches: a trailhead,
  a junction, or a point where the source data was split (for example the end
  of a day stage).
- An **edge** is a piece of trail between two nodes. Its geometry is a polyline
  of straight segments. An edge has a stored direction (start node to end node),
  but it can be walked in both directions.
- A **route** is a named, ordered walk through the network: a list of edges,
  each used forwards or backwards, where each edge ends at the node where the
  next one begins. Where the source data has a hole (an unmapped connection,
  a stretch through a town), a route MAY contain a **gap**: the next edge then
  starts somewhere else (see 4.5).

Edges can be shared by any number of routes. A trail that splits and later
rejoins is simply two edges between the same two nodes; a trail that splits and
never rejoins is two edges leaving the same node.

### 1.2 Peer routes and alternates

The format supports two kinds of relationships between routes:

- **Peer routes** (no hierarchy). When a trail splits into two (or more)
  equally valid routes, each is stored as its own route and none of them is
  marked as primary. Readers MUST NOT treat the order of routes in the file as
  a ranking.
- **Alternates**. A route MAY declare that it is an alternate of another route
  (`alternate_of`, see 4.6). An alternate typically covers only the section
  where it differs, and SHOULD start and end at nodes that lie on its parent
  route. Alternates are optional; a file with only peer routes is fully valid.

Example: a long-distance trail with an official route and a popular alternate
around a river section is stored as two routes, the alternate pointing to the
official one. A trail that has an eastern and a western variant with equal
standing is stored as two peer routes.

### 1.3 Route roles and groups

Every route MAY state its **role** (4.6): a main route, an alternate that
leaves its parent and rejoins it (*detour*), an alternate start or end point
(*terminus*), a side trail to a town or trailhead (*access*), a *section* of
another route, or a *group* that only collects other routes. A route MAY also
name the route it is **part of**: a section names the route it divides, and
any route can belong to a group.

Example from the Continental Divide Trail: the main route is divided into four
state sections; the alternates are collected in one group per state; the
Chief Mountain route is a terminus (it ends at a different border crossing),
the Gila River route a detour, the trail into Silver City an access route.
Roles and groups do not change the network: they tell an app how to present
routes and when an alternate leads back to its parent.

### 1.4 Geometry: integer vectors with anchors

All coordinates live on a fixed integer grid:

- longitude and latitude are integers in units of `10^-p` degrees, where `p`
  is the file's *coordinate precision* (5, 6 or 7; `p = 5` is about 1.1 m,
  `p = 6` about 0.11 m);
- elevation (optional) is an integer in units of `10^-q` meters, where `q` is
  the file's *elevation precision* (0, 1 or 2).

The geometry of each edge is split into **chunks**. Each chunk starts with an
**anchor**: an absolute grid position stored in the chunk directory. After the
anchor, the chunk contains only **vectors** `(dx, dy, dz)`: the difference from
the previous vertex to the next one, in grid units.

Because vectors are differences between positions that are already on the
grid, decoding is exact: there is no rounding and no drift, however long the
trail is. The anchor of each chunk lets a reader start decoding anywhere
without summing vectors from the beginning of the trail.

Segments between vertices are always straight. Curved segment types are
reserved for a future version (see 4.4, `geometry_kind`).

### 1.5 Levels of detail

A file contains one or more **levels**. Level 0 is the full-detail geometry.
Every further level is a simplified version of all edges with a larger
tolerance, for example 160 m, 640 m, 2,560 m. A reader picks the coarsest
level whose tolerance is below what is visible at the current zoom, and uses
level 0 only where it needs full detail.

Distances, positions and snapping MUST always be based on level 0. Higher
levels are for display only.

### 1.6 Trail positions and distances

A **trail position** is a pair `(edge id, distance)`: the distance in
millimeters from the start node of the edge, measured along its level-0
geometry in stored direction. A **route position** is `(route id, distance)`
from the start of the route. The two are convertible using the route's edge
list and the stored edge lengths.

Trail positions are the intended anchor for future layers (waypoints, water
sources, comments, photos). Distances are defined precisely in section 6 so
that every implementation computes the same values.

---

## 2. Conventions

- All multi-byte integers are **little-endian**.
- Types: `u8`, `u16`, `u32`, `u64` unsigned; `i8`, `i32` signed two's
  complement.
- Strings are UTF-8, not null-terminated, and referenced by index into the
  string table (`STRS`). String index 0 is always the empty string and means
  "none".
- Coordinate order is always `x` (longitude), then `y` (latitude), then `z`
  (elevation).
- A **bounding box** (`bbox`) is four `i32` in grid units:
  `min_x, min_y, max_x, max_y`, the minimum and maximum of the coordinates.
  A geometry that crosses the antimeridian therefore gets a box spanning
  almost all longitudes. That is still correct for intersection tests, only
  less selective, and rare for trails.
- All offsets are absolute byte offsets from the start of the file, unless
  stated otherwise.
- `CRC32` is the IEEE 802.3 CRC-32 as used by zlib and PNG.

---

## 3. File layout

```
+-----------------------------------+  offset 0
| File header (64 bytes)            |
+-----------------------------------+
| Section table (count x 32 bytes)  |
+-----------------------------------+
| Sections, each 8-byte aligned     |
|   STRS TAGS NODE EDGE ROUT RTEL   |
|   LEVL CHNK ... GEOM (last)       |
+-----------------------------------+
```

Writers SHOULD place all table sections before `GEOM`, and `GEOM` last, so
that a reader that loads a file over a network can fetch all tables with one
request and then only the chunks it needs.

### 3.1 File header

| Offset | Size | Type   | Field                  | Description |
|-------:|-----:|--------|------------------------|-------------|
| 0      | 8    | bytes  | `magic`                | `89 54 56 52 0D 0A 1A 0A` (`\x89TVR\r\n\x1a\n`) |
| 8      | 2    | u16    | `version_major`        | 0 for this draft |
| 10     | 2    | u16    | `version_minor`        | 2 for this draft |
| 12     | 4    | u32    | `header_size`          | 64 |
| 16     | 4    | u32    | `flags`                | bit 0: file has elevation. Other bits 0. |
| 20     | 1    | i8     | `coord_precision`      | `p`, 5 to 7 |
| 21     | 1    | i8     | `elevation_precision`  | `q`, 0 to 2 (ignored without elevation) |
| 22     | 2    | u16    | reserved               | 0 |
| 24     | 4    | u32    | `section_count`        | number of entries in the section table |
| 28     | 4    | u32    | reserved               | 0 |
| 32     | 8    | u64    | `section_table_offset` | usually 64 |
| 40     | 16   | 4×i32  | `bbox`                 | bounding box of all level-0 geometry |
| 56     | 4    | u32    | reserved               | 0 |
| 60     | 4    | u32    | `header_crc`           | CRC32 of bytes 0 to 59 followed by the whole section table |

The magic bytes follow the PNG convention: the first byte has the high bit set
and the line-ending bytes detect files damaged by text-mode transfers.

**Versioning.** A reader MUST reject a file whose `version_major` it does not
support. A reader SHOULD accept a file with a higher `version_minor` than it
knows, ignoring non-critical sections it does not understand. Before 1.0, any
change may be incompatible: a reader of a draft version MUST reject a draft
`version_minor` it does not know.

Changes from 0.1 to 0.2: `RTEL` entries carry a gap bit, so the edge index
moved from `e >> 1` to `e >> 2` (4.5); `ROUT` gained a role in `flags` and the
field `part_of`, and groups have no entries (4.6); the recommended levels are
160 m, 640 m and 2,560 m (8.1). A reader MAY still read 0.1 files: their entries
use `e >> 1` and have no gaps, and their routes have role 0 and no `part_of`.

### 3.2 Section table

`section_count` entries of 32 bytes:

| Offset | Size | Type  | Field    | Description |
|-------:|-----:|-------|----------|-------------|
| 0      | 4    | bytes | `type`   | four ASCII characters, e.g. `NODE` |
| 4      | 4    | u32   | `flags`  | bit 0: critical. Other bits 0. |
| 8      | 8    | u64   | `offset` | start of the section, multiple of 8 |
| 16     | 8    | u64   | `length` | length in bytes (without padding) |
| 24     | 4    | u32   | `crc`    | CRC32 of the section's `length` bytes |
| 28     | 4    | u32   | `count`  | number of records for table sections, else 0 |

Each section type MUST appear at most once. Gaps between sections MUST be
filled with zero bytes.

If a reader finds a section type it does not know: if the critical flag is
set, it MUST reject the file; otherwise it MUST ignore the section. All
section types defined in this version are critical except `TAGS`.

Readers SHOULD verify CRCs when a file is imported from an outside source, and
MAY skip verification for files they wrote themselves.

### 3.3 Section overview

| Type   | Required | Record size | Content |
|--------|----------|------------:|---------|
| `STRS` | yes      | variable    | string table |
| `TAGS` | no       | 16          | key/value tags for the file, nodes, edges, routes |
| `NODE` | yes      | 24          | nodes |
| `EDGE` | yes      | 64          | edges |
| `ROUT` | yes      | 48          | routes |
| `RTEL` | yes      | 4           | route edge lists |
| `LEVL` | yes      | 16          | levels of detail |
| `CHNK` | yes      | 64          | chunk directory |
| `GEOM` | yes      | variable    | encoded chunk vectors |

---

## 4. Sections

### 4.1 `STRS`: string table

| Offset        | Size        | Type  | Field     |
|--------------:|------------:|-------|-----------|
| 0             | 4           | u32   | `count` (number of strings, at least 1) |
| 4             | 4×(count+1) | u32[] | `offsets` into `data`, ascending |
| 4×(count+2)   | variable    | bytes | `data` (UTF-8) |

String `i` is `data[offsets[i] ..< offsets[i+1]]`. String 0 MUST be empty
(`offsets[0] = offsets[1] = 0`). Writers SHOULD store each distinct string
once.

### 4.2 `TAGS`: key/value tags

Records of 16 bytes, sorted numerically by `(kind, index, key)`:

| Offset | Size | Type | Field   | Description |
|-------:|-----:|------|---------|-------------|
| 0      | 4    | u32  | `kind`  | 0 file, 1 node, 2 edge, 3 route |
| 4      | 4    | u32  | `index` | record index in `NODE`, `EDGE` or `ROUT`; 0 for the file |
| 8      | 4    | u32  | `key`   | string index |
| 12     | 4    | u32  | `value` | string index |

Recommended file tags: `name`, `description`, `attribution`, `license`,
`source`, `generator`, `created` (ISO 8601).

Many trail data sources require attribution (for example OpenStreetMap data
under the ODbL). A writer that converts such data MUST copy the source's
attribution and license into the `attribution` and `license` file tags, and
readers SHOULD display them.

### 4.3 `NODE`: nodes

Records of 24 bytes:

| Offset | Size | Type | Field   | Description |
|-------:|-----:|------|---------|-------------|
| 0      | 8    | u64  | `id`    | stable id, non-zero, unique among nodes in the file |
| 8      | 4    | i32  | `x`     | longitude, grid units |
| 12     | 4    | i32  | `y`     | latitude, grid units |
| 16     | 4    | i32  | `z`     | elevation, elevation units (0 without elevation) |
| 20     | 4    | u32  | `flags` | 0 |

### 4.4 `EDGE`: edges

Records of 64 bytes:

| Offset | Size | Type  | Field          | Description |
|-------:|-----:|-------|----------------|-------------|
| 0      | 8    | u64   | `id`           | stable id, non-zero, unique among edges in the file |
| 8      | 4    | u32   | `start_node`   | index into `NODE` |
| 12     | 4    | u32   | `end_node`     | index into `NODE` (may equal `start_node` for a loop) |
| 16     | 4    | u32   | `name`         | string index, 0 for none |
| 20     | 4    | u32   | `flags`        | bits 0–3: `geometry_kind`. Other bits 0. |
| 24     | 8    | u64   | `length_mm`    | length of the level-0 geometry, millimeters (section 6) |
| 32     | 4    | u32   | `ascent_dm`    | total ascent in stored direction, decimeters |
| 36     | 4    | u32   | `descent_dm`   | total descent in stored direction, decimeters |
| 40     | 4    | u32   | `vertex_count` | number of level-0 vertices, at least 2 |
| 44     | 4    | u32   | reserved       | 0 |
| 48     | 16   | 4×i32 | `bbox`         | bounding box of the level-0 geometry |

`geometry_kind` 0 means a polyline of straight segments; it is the only kind
defined in this version. A reader MUST NOT interpret the geometry of an edge
with an unknown `geometry_kind`; it MAY still use the edge's nodes, length and
route membership.

`length_mm`, `ascent_dm` and `descent_dm` are authoritative: readers SHOULD
display the stored values instead of recomputing them. How ascent and descent
are computed (smoothing, thresholds) is up to the writer, because there is no
single correct method for noisy elevation data. Without elevation, both are 0.

### 4.5 `RTEL`: route edge lists

An array of `u32` entries. Entry value `e` means:

| Bits | Meaning |
|------|---------|
| 0    | 0: the edge is walked forwards (start node to end node); 1: backwards |
| 1    | 1: **gap** before this entry: it does not continue where the previous entry ended |
| 2–31 | edge index (`e >> 2`) |

Each route owns a contiguous range of entries (see 4.6). The first entry of a
route MUST NOT have the gap bit set.

A gap says that the source data has no geometry between two places the route
connects, for example an unmapped connection or a road walk through a town.
Writers SHOULD NOT use gaps where the network has a connecting edge, and MUST
NOT invent geometry to close a gap without marking it (for example with the
edge tag `gap=yes`). A gap has no length: route lengths, ascent, descent and
route positions count only the route's edges. Readers SHOULD show a gap, for
example as a dashed straight line, and MUST NOT offer it as part of the trail
for navigation.

### 4.6 `ROUT`: routes

Records of 48 bytes:

| Offset | Size | Type | Field          | Description |
|-------:|-----:|------|----------------|-------------|
| 0      | 8    | u64  | `id`           | stable id, non-zero, unique among routes in the file |
| 8      | 4    | u32  | `name`         | string index, 0 for none |
| 12     | 4    | u32  | `flags`        | bits 0–3: `role` (see below). Other bits 0. |
| 16     | 4    | u32  | `alternate_of` | 0: not an alternate. Otherwise `parent route index + 1`. |
| 20     | 4    | u32  | `first_entry`  | index of the first entry in `RTEL` |
| 24     | 4    | u32  | `entry_count`  | number of entries; 0 only for a group |
| 28     | 4    | u32  | `part_of`      | 0: none. Otherwise `route index + 1` of the route this one is part of. |
| 32     | 8    | u64  | `length_mm`    | sum of the edge lengths |
| 40     | 4    | u32  | `ascent_dm`    | total ascent in walking direction |
| 44     | 4    | u32  | `descent_dm`   | total descent in walking direction |

Roles:

| `role` | Name     | Meaning |
|-------:|----------|---------|
| 0      | –        | not stated |
| 1      | main     | a complete trail; several main routes are peers |
| 2      | detour   | an alternate that leaves its parent and rejoins it |
| 3      | terminus | an alternate start or end: one end on its parent, the other where the parent does not go |
| 4      | access   | a side trail that connects the network to a town, trailhead, road or resupply |
| 5      | section  | a named part of the route given in `part_of`, for example a state or a stage |
| 6      | group    | a collection of routes; it has no entries of its own |

Readers MUST treat the values 7 to 15 like 0. The role is a statement of the
writer about intent; readers MUST NOT rely on it for the structure of the
network (for example, check where a detour really rejoins its parent).

Rules:

- Consecutive entries MUST connect: the node where entry `k` ends (taking its
  direction into account) MUST be the node where entry `k+1` starts, unless
  entry `k+1` has the gap bit (4.5).
- A route with role 6 (group) MUST have `entry_count` 0, `length_mm`,
  `ascent_dm` and `descent_dm` 0, and `first_entry` at most the number of
  entries in `RTEL`. Every other route MUST have at least one entry.
- `alternate_of` MUST NOT point to the route itself, and following
  `alternate_of` links MUST NOT form a cycle. It SHOULD NOT point to a group.
- A detour SHOULD start and end at nodes of its parent; a terminus SHOULD have
  exactly one end on its parent; an access route SHOULD have one end on another
  route of the network.
- `part_of` MUST NOT point to the route itself, and following `part_of` links
  MUST NOT form a cycle. A section SHOULD be part of a route that is not a
  group, and its edges SHOULD be edges of that route; other routes SHOULD be
  part of a group, if of anything.
- Every edge SHOULD be part of at least one route.

### 4.7 `LEVL`: levels of detail

Records of 16 bytes, ordered by ascending tolerance. Record 0 is level 0.

| Offset | Size | Type | Field          | Description |
|-------:|-----:|------|----------------|-------------|
| 0      | 4    | u32  | `tolerance_mm` | maximum horizontal deviation from level 0 (level 0: from the source data, informative) |
| 4      | 4    | u32  | `first_chunk`  | index of the level's first record in `CHNK` |
| 8      | 4    | u32  | `chunk_count`  | number of chunks of this level |
| 12     | 4    | u32  | `flags`        | 0 |

Rules:

- Every level MUST contain every edge, with at least its two end vertices.
- The vertices of level `k` MUST be a subset of the vertices of level
  `k - 1` (nested levels). This keeps lines from jumping when the zoom
  changes, and every vertex of every level has a well-defined level-0
  distance (used for `start_mm`).

### 4.8 `CHNK`: chunk directory

Records of 64 bytes. Records are ordered by level, then edge index, then
`first_vertex`. The chunks of one level are the range given in `LEVL`.

| Offset | Size | Type  | Field          | Description |
|-------:|-----:|-------|----------------|-------------|
| 0      | 8    | u64   | `geom_offset`  | start of the payload, relative to the start of `GEOM` |
| 8      | 4    | u32   | `geom_length`  | payload length in bytes |
| 12     | 4    | u32   | `edge`         | index into `EDGE` |
| 16     | 4    | u32   | `first_vertex` | index of the anchor among the edge's vertices at this level |
| 20     | 4    | u32   | `vertex_count` | vertices in this chunk including the anchor, at least 2 |
| 24     | 4    | i32   | `anchor_x`     | grid units |
| 28     | 4    | i32   | `anchor_y`     | grid units |
| 32     | 4    | i32   | `anchor_z`     | elevation units (0 without elevation) |
| 36     | 4    | u32   | reserved       | 0 |
| 40     | 8    | u64   | `start_mm`     | level-0 distance of the anchor from the edge's start node |
| 48     | 16   | 4×i32 | `bbox`         | bounding box of the chunk's vertices |

Rules for the chunks of one edge at one level:

- The first chunk's anchor MUST equal the edge's start node; the last
  vertex of the last chunk MUST equal the edge's end node.
- Consecutive chunks overlap by exactly one vertex: the last vertex of a chunk
  is the anchor of the next one, so `first_vertex` of the next chunk is
  `first_vertex + vertex_count - 1` of the previous. Each chunk can therefore
  be decoded and drawn on its own without gaps.
- `vertex_count` MUST NOT exceed 65,536. Writers SHOULD use at most 1,024
  vertices per chunk (section 8).

### 4.9 `GEOM`: geometry payload

The concatenated chunk payloads. Each payload contains `vertex_count - 1`
vectors, see section 5. Payloads do not need to be in the same order as their
directory records (see 8.4).

---

## 5. Vector encoding

### 5.1 Varints

An unsigned integer is written as a **varint** (unsigned LEB128, as in
Protocol Buffers): 7 bits per byte, least significant group first, the high
bit of each byte set if more bytes follow. A varint in this format MUST NOT be
longer than 5 bytes.

A signed value `n` is first mapped with **zigzag** encoding to
`(n << 1) ^ (n >> 31)` (arithmetic shift), so small negative and positive
numbers both get short varints: 0 → 0, −1 → 1, 1 → 2, −2 → 3, …

### 5.2 Vectors

Each vector is two or three zigzag varints:

```
dx  dy  [dz]        ; dz only if the file has elevation
```

Decoding a chunk:

```
x, y, z = anchor_x, anchor_y, anchor_z
emit (x, y, z)
repeat vertex_count - 1 times:
    x = wrap(x + read_zigzag())
    y = y + read_zigzag()
    z = z + read_zigzag()          ; only with elevation
    emit (x, y, z)
```

`wrap` keeps longitudes in `[-180°, 180°)` so that trails crossing the
antimeridian stay small: with `U = 360 × 10^p`, if `x ≥ U/2` subtract `U`,
if `x < −U/2` add `U`. Writers compute `dx` as the wrapped difference, which is
always in `[−U/2, U/2)`.

Latitudes MUST stay within ±90°. Two consecutive vertices MUST NOT be equal in
`x` and `y` (no zero-length segments); readers SHOULD nevertheless tolerate
them.

---

## 6. Distances

Distances are horizontal (2D) and computed on the WGS 84 ellipsoid with a
local approximation per segment. The formula below is normative: it defines
the distance, so every implementation gets the same numbers.

Level-0 segments SHOULD NOT be longer than 1 km; writers insert intermediate
vertices where needed. Within this limit the formula is within 0.01 mm of the
exact geodesic distance, and it makes no practical difference whether a
segment is drawn as a geodesic or as a straight line on a Mercator map (a few
centimeters at most). For much longer segments both effects grow quickly: at
50 km the distance error is about 1 m and the two ways of drawing the segment
can be tens of meters apart.

For a segment from `(λ1, φ1)` to `(λ2, φ2)` (longitude, latitude in radians,
converted from grid units):

```
a  = 6378137.0                     ; WGS 84 semi-major axis, meters
f  = 1 / 298.257223563
e2 = f × (2 − f)

φm = (φ1 + φ2) / 2
s  = sin(φm)
w  = 1 − e2 × s × s
M  = a × (1 − e2) / (w × sqrt(w))  ; meridional radius of curvature
N  = a / sqrt(w)                   ; prime vertical radius of curvature
Δλ = λ2 − λ1, wrapped to [−π, π)

dy = (φ2 − φ1) × M
dx = Δλ × N × cos(φm)
d  = sqrt(dx × dx + dy × dy)       ; meters
```

The formula uses only basic arithmetic, `sqrt`, `sin` and `cos`, so results
are reproducible across platforms (`sqrt` is exactly rounded in IEEE 754;
`sin` and `cos` may differ in the last bit between math libraries).

- The length of an edge is the sum of its level-0 segment distances, computed
  in double precision and rounded to the nearest millimeter for `length_mm`.
- `start_mm` of a chunk is the same running sum up to its anchor, rounded to
  the nearest millimeter.
- A reader computing a position inside a chunk adds the segment distances from
  the anchor to `start_mm`. Results of different implementations may differ in
  the last bits of floating-point arithmetic, but not by anything close to a
  millimeter, because the running sum restarts at every chunk.

Distances along a route add up the `length_mm` of its edges in route order;
gaps (4.5) add nothing.

---

## 7. Validation

A file is valid if all of the following hold. Readers SHOULD check them when
importing files from outside sources.

1. Magic and `header_size` are correct, and `header_crc` (header and
   section table) and all section CRCs match.
2. All required sections are present exactly once; sections lie within the
   file and do not overlap; record sections have a length of
   `count × record size`.
3. All indices (nodes, edges, routes, strings, entries, chunks) are in range;
   all ids of one kind are unique and non-zero.
4. Every edge has at every level a complete, gap-free sequence of chunks as
   described in 4.8, whose first and last vertex match the edge's nodes.
5. Level-0 vertex counts match `vertex_count` in `EDGE`.
6. Every chunk payload decodes to exactly `vertex_count − 1` vectors and
   uses exactly `geom_length` bytes; no varint is longer than 5 bytes.
7. Routes connect as described in 4.6 (except at gaps), groups have no
   entries and all other routes have some, and `alternate_of` and `part_of`
   have no cycles.
8. `length_mm` and `start_mm` agree with section 6 within 1 mm per chunk.

---

## 8. Writing guide (informative)

### 8.1 Pipeline

1. Read the source and build the network: each continuous line becomes an
   edge; line ends that coincide (after quantization) become shared nodes.
   Where a route of the source has a hole, keep it as one route with a gap
   (4.5) rather than splitting it into several routes or inventing a line.
2. Quantize all vertices to the grid and drop consecutive duplicates.
3. Optionally simplify level 0 with a small tolerance, for example 1 to 2 m,
   using Douglas–Peucker in 3D (horizontal and elevation in meters). In our
   measurements this is the largest single size reduction. Keep level-0
   segments at most 1 km long (section 6).
4. Build the levels by running Douglas–Peucker on the level-0 vertices with
   increasing tolerances. Douglas–Peucker produces nested results by
   construction: with a larger tolerance it stops splitting earlier, so it
   keeps a subset of the vertices it keeps with a smaller one. A tolerance step
   of about 4× per level works well; the recommended levels are 160 m, 640 m
   and 2,560 m. Finer levels do not pay off: a reader would pick a 10 m or 40 m
   level only when the map shows a few tens of kilometers, and level 0 of such
   an area is small enough to decode and draw (about 1,000 vertices for 40 km
   of the Continental Divide Trail at 1 m). In that trail, the levels 10 m and
   40 m took a third of the file (288 of 889 KB). Stop adding levels once a
   level hardly removes vertices.
5. Split each edge per level into chunks of at most 1,024 vertices, with
   one vertex of overlap.
6. Compute lengths and chunk start distances on level 0 (section 6),
   ascent and descent, and bounding boxes.
7. Write the tables, then `GEOM`, then fill in offsets and CRCs.

### 8.2 Choosing precision

| Use case                          | `p` | Grid      | `q` |
|-----------------------------------|----:|-----------|----:|
| Navigation, planning (default)    | 5   | ≈ 1.1 m   | 0   |
| Archiving recorded tracks         | 6   | ≈ 0.11 m  | 1   |
| Survey-grade data                 | 7   | ≈ 0.011 m | 2   |

Consumer GPS is typically accurate to a few meters, so `p = 5` loses nothing
that matters on a trail.

### 8.3 Stable ids

Ids identify nodes, edges and routes across versions of a file. Editors SHOULD
keep ids when they change an object's geometry or attributes and SHOULD create
new random 64-bit ids for new objects. When an edge is split or merged, the
resulting edges get new ids. Tracking how ids map between versions is left to
a future version.

### 8.4 Ordering for partial loading

Writers SHOULD store the payloads of the coarsest level first in `GEOM` and
level 0 last, ordered along each edge. A reader that downloads a file
progressively then gets a complete overview first.

---

## 9. Reading guide (informative)

- **Open:** memory-map the file. Read the header and the section table. All
  tables are arrays of fixed-size records and can be used in place.
- **Overview:** pick the level whose `tolerance_mm` is just below the ground
  size of one screen point and decode all its chunks. For a 5,000 km trail the
  coarse levels hold only a few thousand vertices.
- **Detail around the user:** take the GPS position, select level-0 chunks
  whose `bbox` (expanded by the search radius) contains it, decode them and
  find the nearest segment. The foot of the perpendicular gives the trail
  position: `start_mm` of the chunk plus the distances up to that point.
- **Planning elsewhere:** the same, with the visible map area instead of the
  GPS position.
- **Distance to a point ahead:** convert both trail positions to route
  positions and subtract. A gap in the route between them adds no distance;
  an app should say that the route has a gap there.
- **Alternates:** the role of a route (4.6) tells whether an alternate leads
  back to its parent (detour), ends somewhere else (terminus) or leads off the
  trail (access); `part_of` groups routes for lists and filters.

---

## 10. Size reference (informative)

Complete files written by the prototype (`tools/prototype/tvr.py`) from a
57.4 km test track (Teton Crest Trail, 4 day stages, 2,733 points with
elevation; source GPX 301 KB). Deviation is measured from every source point
to the level-0 geometry.

| Settings                                              | File size | Max. deviation (horizontal / vertical) |
|-------------------------------------------------------|----------:|----------------------------------------|
| GPX source (with timestamps)                          | 301 KB    | –                                      |
| Lossless: `p = 6`, `q = 1`, all points, level 0 only  | 13.8 KB   | 0 / 0                                  |
| Lossless with 3 LOD levels                            | 15.2 KB   | 0 / 0                                  |
| Default: `p = 5`, `q = 0`, 1 m, 3 LOD levels          | 9.3 KB    | 1.5 m / 1.1 m                          |
| `p = 5`, `q = 0`, 2 m, 3 LOD levels                   | 7.9 KB    | 2.4 m / 1.9 m                          |
| `p = 5`, `q = 0`, 5 m, 3 LOD levels                   | 6.2 KB    | 5.5 m / 4.2 m                          |
| Default with the 0.1 levels 10 m and 40 m in addition | 12.9 KB   | 1.5 m / 1.1 m                          |

Vertices per level with the default settings: 2,113 (level 0, 1 m),
63 (160 m), 18 (640 m), 8 (2,560 m). Level 0 costs about 3 bytes per vertex.
The 10 m and 40 m levels of version 0.1 had 598 and 194 vertices.

Real long-distance trail: the Continental Divide Trail from OpenStreetMap
(main route of 4,833 km and 33 alternates, 195 edges, with elevation from
SRTM) is 601 KB with the default settings and 889 KB with the
0.1 levels; the same data as GPX is 13.2 MB (2.1 MB gzip-compressed). Maximum
deviation from the source points is 1.6 m horizontally and 1.5 m vertically.
The data is not part of this repository.

---

## 11. Prior art and rationale (informative)

- **TWKB** (Tiny Well-Known Binary) stores coordinates as integers at a chosen
  decimal precision, delta-encoded and zigzag-varint coded. `.tvr` uses the
  same vector encoding.
- **FlatGeobuf** puts the version into its magic bytes, keeps data aligned so
  it can be read without copying, and leaves compression out of the format to
  keep random access simple. `.tvr` follows all three choices.
- **PMTiles** keeps a small directory in front of the data so that clients can
  fetch exactly the parts they need with range requests. `.tvr` places all
  tables before `GEOM` for the same reason.
- **Absolute vs. relative vectors.** Summing independently rounded direction
  vectors accumulates error (in our test up to 17 m horizontally and 14 m in
  elevation over 57 km). Taking differences between positions that are already
  on the grid avoids this entirely, and per-chunk anchors allow random access.
- **Cartesian vs. polar vectors.** Storing direction and length instead of
  `(dx, dy, dz)` was about 12 % larger at equal accuracy in our test, and
  decoding needs trigonometric functions.
- **Straight segments vs. curves.** Map renderers draw straight segments, and
  nearest-point and length calculations on straight segments are exact and
  identical in every implementation. Curves are reserved via
  `geometry_kind`.
- **Graph instead of a single line.** Long-distance trails have alternates,
  branches and shared sections. A graph stores each piece once and lets any
  number of routes use it, with or without hierarchy.

---

## 12. Reserved for future versions

- Waypoints and points of interest attached to trail positions.
- References for community content (comments, photos, conditions).
- Recorded tracks with timestamps.
- Curved segments (`geometry_kind` other than 0).
- Optional compression of chunk payloads.
- A spatial index for very large networks.
- Id lineage, so content can follow edges that were split or merged.
- Signatures or hashes for files shared through a community hub.

## 13. Open questions

- Registration of the Apple Uniform Type Identifier and a MIME type. The
  extension `.tvr` is also used by a few unrelated programs (Navicat, an old
  TrackView video format, VMware ThinApp); on Apple platforms the app's
  exported type identifier decides which app opens a file.
- Chunk size and level tolerances for networks very different from a
  long-distance trail, such as a dense regional path network.
- Directory overhead at coarse levels: every edge needs at least one 64-byte
  chunk record per level, even where the level keeps only its two end
  vertices. In the Continental Divide Trail (195 edges) the chunk records are
  12.5 KB per level, 81 % of the 2,560 m level. Chunks that span several
  edges at coarse levels would remove most of this; this needs a change to
  `CHNK` and is left for a later version.
