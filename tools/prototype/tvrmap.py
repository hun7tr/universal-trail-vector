"""Map layers for the .tvr prototype (SPEC.md 1.6, 4.10 to 4.14, 5.3, 5.4, Appendix A).

Non-normative, pure Python standard library like tvr.py. `MapBuilder` collects
sources and layers and turns them into the sections SRCS, MLAY, MCLS, MTIL and
MDAT when `tvr.Network.write` runs. `MapReader` decodes and checks them.
"""
import json
import math
import os
import struct
import zlib

SRCS = struct.Struct("<IIIIII")  # 24
MLAY = struct.Struct("<IIIIIIIIIIiI4I")  # 64
MCLS = struct.Struct("<IIII")  # 16
MTIL = struct.Struct("<QIIIBBHIIII4i")  # 56
for _s, _n in ((SRCS, 24), (MLAY, 64), (MCLS, 16), (MTIL, 56)):
    assert _s.size == _n, (_s.format, _s.size)

MAP_RECORDS = {b"SRCS": SRCS, b"MLAY": MLAY, b"MCLS": MCLS, b"MTIL": MTIL}
MAP_SECTIONS = (b"SRCS", b"MLAY", b"MCLS", b"MTIL", b"MDAT")

ELEVATION, CLASSES, LINES, AREAS, POINTS = 1, 2, 3, 4, 5
KIND_NAMES = {ELEVATION: "elevation", CLASSES: "classes", LINES: "lines", AREAS: "areas", POINTS: "points"}
TILE = 256
MAX_LEVELS = 4
MAX_RAW = 16 * 1024 * 1024
COMPRESSION_NONE, COMPRESSION_ZLIB = 0, 1

# Appendix A: class codes
CODES = {
    100: "land cover, other", 110: "coniferous forest", 111: "spruce-fir forest", 112: "Douglas-fir forest",
    113: "lodgepole pine forest", 114: "ponderosa pine forest", 115: "pinyon-juniper woodland",
    116: "subalpine woodland", 120: "broadleaf forest", 121: "aspen forest", 122: "riparian forest",
    123: "oak woodland", 130: "mixed forest", 140: "shrubland", 141: "sagebrush steppe", 142: "desert scrub",
    150: "grassland or meadow", 151: "alpine tundra", 152: "herbaceous wetland", 160: "rock, scree or barren",
    161: "sand or dunes", 170: "snow or ice", 180: "open water", 190: "developed", 191: "cropland or pasture",
    200: "path, other", 201: "trail or footpath", 202: "paved footway", 203: "track", 204: "steps",
    205: "bridleway", 206: "cycleway", 210: "road, other", 211: "motorway", 212: "major road",
    213: "secondary road", 214: "minor road", 215: "service road",
    300: "water line, other", 301: "stream, perennial", 302: "stream, intermittent", 303: "canal or ditch",
    304: "connector",
    350: "water area, other", 351: "lake or pond", 352: "lake or pond, intermittent", 353: "reservoir",
    354: "river", 355: "wetland", 356: "glacier or permanent snowfield",
    400: "burned area, other", 401: "wildfire", 402: "prescribed fire",
    500: "point, other", 501: "trailhead", 502: "campsite", 503: "drinking water", 504: "spring", 505: "peak",
    506: "pass or saddle", 507: "viewpoint", 508: "waterfall", 509: "parking", 510: "toilet",
    511: "shelter or hut", 512: "information",
}


def known_code(code):
    """The code itself if known, else its fallback (SPEC.md Appendix A), else None."""
    for c in (code, code - code % 10, code - code % 50):
        if c in CODES:
            return c
    return None


def rnd(x):
    return math.floor(x + 0.5)


def zigzag(n):
    return ((n << 1) ^ (n >> 31)) & 0xFFFFFFFF


def unzigzag(u):
    return (u >> 1) ^ -(u & 1)


def put_varint(out, u):
    while u >= 0x80:
        out.append((u & 0x7F) | 0x80)
        u >>= 7
    out.append(u)


class MapError(Exception):
    pass


def get_varint(buf, pos):
    result = shift = 0
    for i in range(5):
        if pos + i >= len(buf):
            raise MapError("payload ends inside a varint")
        b = buf[pos + i]
        if i == 4 and b > 0x0F:
            raise MapError("varint longer than 32 bits")
        result |= (b & 0x7F) << shift
        if b < 0x80:
            return result, pos + i + 1
        shift += 7
    raise MapError("varint longer than 5 bytes")


def tile_box(col, row, n_k, cs):
    """Bounding box of a tile in grid units (cs per degree), rounded outward (SPEC.md 4.13)."""
    def fdiv(a, b):
        return a // b

    def cdiv(a, b):
        return -((-a) // b)
    return (fdiv(cs * (TILE * col - 180 * n_k), n_k), fdiv(cs * (90 * n_k - TILE * (row + 1)), n_k),
            cdiv(cs * (TILE * (col + 1) - 180 * n_k), n_k), cdiv(cs * (90 * n_k - TILE * row), n_k))


# --------------------------------------------------------------------------
# Raster tiles (SPEC.md 5.3)
# --------------------------------------------------------------------------
def encode_mask(mask):
    """mask: 256 rows of 256 bools."""
    out = bytearray()
    if all(all(r) for r in mask):
        put_varint(out, 0)
        return out
    put_varint(out, 1)
    for r in mask:
        runs, cur, n = [], False, 0  # runs alternate: no data, data, no data, ...
        for v in r:
            if v == cur:
                n += 1
            else:
                runs.append(n)
                cur, n = v, 1
        if cur:
            runs.append(n)  # a trailing no-data run is left out
        put_varint(out, len(runs))
        for n in runs:
            put_varint(out, n)
    return out


def decode_mask(buf, pos):
    kind, pos = get_varint(buf, pos)
    if kind == 0:
        return [[True] * TILE for _ in range(TILE)], pos
    if kind != 1:
        raise MapError(f"unknown mask kind {kind}")
    mask = []
    for _ in range(TILE):
        n, pos = get_varint(buf, pos)
        row, cur = [], False
        for _ in range(n):
            length, pos = get_varint(buf, pos)
            row += [cur] * length
            cur = not cur
        if len(row) > TILE:
            raise MapError("mask row longer than 256 cells")
        row += [False] * (TILE - len(row))
        mask.append(row)
    return mask, pos


def predict(vals, mask, i, j, last):
    w = mask[j][i - 1] if i > 0 else False
    n = mask[j - 1][i] if j > 0 else False
    nw = mask[j - 1][i - 1] if i > 0 and j > 0 else False
    if w and n and nw:
        return vals[j][i - 1] + vals[j - 1][i] - vals[j - 1][i - 1]
    if w:
        return vals[j][i - 1]
    if n:
        return vals[j - 1][i]
    return last


def encode_raster_tile(kind, vals, mask):
    out = encode_mask(mask)
    count = 0
    if kind == ELEVATION:
        last = 0
        for j in range(TILE):
            for i in range(TILE):
                if mask[j][i]:
                    r = vals[j][i] - predict(vals, mask, i, j, last)
                    if not -2**31 <= r < 2**31:
                        raise MapError("elevation residual out of range")
                    put_varint(out, zigzag(r))
                    last = vals[j][i]
                    count += 1
    else:
        run_class, run_len = None, 0
        for j in range(TILE):
            for i in range(TILE):
                if mask[j][i]:
                    count += 1
                    if vals[j][i] == run_class:
                        run_len += 1
                    else:
                        if run_len:
                            put_varint(out, run_class)
                            put_varint(out, run_len)
                        run_class, run_len = vals[j][i], 1
        if run_len:
            put_varint(out, run_class)
            put_varint(out, run_len)
    return bytes(out), count


def decode_raster_tile(kind, buf, class_count=0):
    """Returns (values, mask, count): 256 x 256 lists, None where no data."""
    mask, pos = decode_mask(buf, 0)
    vals = [[None] * TILE for _ in range(TILE)]
    count = 0
    if kind == ELEVATION:
        last = 0
        for j in range(TILE):
            for i in range(TILE):
                if mask[j][i]:
                    u, pos = get_varint(buf, pos)
                    v = predict(vals, mask, i, j, last) + unzigzag(u)
                    vals[j][i] = last = v
                    count += 1
    else:
        cells = [(j, i) for j in range(TILE) for i in range(TILE) if mask[j][i]]
        k = 0
        while k < len(cells):
            c, pos = get_varint(buf, pos)
            n, pos = get_varint(buf, pos)
            if c >= class_count:
                raise MapError(f"class index {c} out of range")
            if n == 0 or k + n > len(cells):
                raise MapError("bad class run")
            for j, i in cells[k:k + n]:
                vals[j][i] = c
            k += n
        count = len(cells)
    if pos != len(buf):
        raise MapError(f"raster payload has {len(buf) - pos} unused bytes")
    return vals, mask, count


# --------------------------------------------------------------------------
# Vector tiles (SPEC.md 5.4)
# --------------------------------------------------------------------------
def encode_vector_tile(kind, features, box, U):
    """features: (class, name_index, attribute, parts); parts are lists of (x, y) grid points."""
    out = bytearray()
    put_varint(out, len(features))
    px, py = box[0], box[1]
    for cls, name, attr, parts in features:
        put_varint(out, cls)
        put_varint(out, name)
        put_varint(out, attr)
        if kind != POINTS:
            put_varint(out, len(parts))
        for part in parts:
            if kind != POINTS:
                put_varint(out, len(part))
            for x, y in part:
                dx = (x - px + U // 2) % U - U // 2  # wrapped difference, SPEC.md 5.2
                put_varint(out, zigzag(dx))
                put_varint(out, zigzag(y - py))
                px, py = x, y
    return bytes(out)


def decode_vector_tile(kind, buf, box, U, class_count, string_count):
    def wrap(x):
        h = U // 2
        while x >= h:
            x -= U
        while x < -h:
            x += U
        return x

    n, pos = get_varint(buf, 0)
    px, py = box[0], box[1]
    feats = []
    min_points = {LINES: 2, AREAS: 3, POINTS: 1}[kind]
    for _ in range(n):
        cls, pos = get_varint(buf, pos)
        name, pos = get_varint(buf, pos)
        attr, pos = get_varint(buf, pos)
        if cls >= class_count:
            raise MapError(f"class index {cls} out of range")
        if name >= string_count:
            raise MapError(f"string index {name} out of range")
        nparts = 1
        if kind != POINTS:
            nparts, pos = get_varint(buf, pos)
            if nparts < 1:
                raise MapError("feature without parts")
        parts = []
        for _ in range(nparts):
            npts = 1
            if kind != POINTS:
                npts, pos = get_varint(buf, pos)
                if npts < min_points:
                    raise MapError(f"part with {npts} points")
            pts = []
            for _ in range(npts):
                dx, pos = get_varint(buf, pos)
                dy, pos = get_varint(buf, pos)
                px = wrap(px + unzigzag(dx))
                py = py + unzigzag(dy)
                pts.append((px, py))
            parts.append(pts)
        feats.append((cls, name, attr, parts))
    if pos != len(buf):
        raise MapError(f"vector payload has {len(buf) - pos} unused bytes")
    return feats


def simplify(points, tol_m, cs):
    """Douglas-Peucker on grid points in a local metric frame. Keeps first and last point."""
    if tol_m <= 0 or len(points) <= 2:
        return list(points)
    lat0 = points[0][1] / cs
    kx = 111319.49 * math.cos(math.radians(lat0)) / cs
    ky = 110946.26 / cs
    xy = [(p[0] * kx, p[1] * ky) for p in points]
    keep = [False] * len(points)
    keep[0] = keep[-1] = True
    stack = [(0, len(points) - 1)]
    while stack:
        a, b = stack.pop()
        ax, ay = xy[a]
        bx, by = xy[b]
        dx, dy = bx - ax, by - ay
        L2 = dx * dx + dy * dy
        best, bi = -1.0, -1
        for k in range(a + 1, b):
            px, py = xy[k][0] - ax, xy[k][1] - ay
            if L2 == 0:
                ex, ey = px, py
            else:
                t = max(0.0, min(1.0, (px * dx + py * dy) / L2))
                ex, ey = px - t * dx, py - t * dy
            d = math.sqrt(ex * ex + ey * ey)  # not hypot: other languages must get the same bits
            if d > best:
                best, bi = d, k
        if best > tol_m:
            keep[bi] = True
            stack.append((a, bi))
            stack.append((bi, b))
    return [p for p, k in zip(points, keep) if k]


# --------------------------------------------------------------------------
# Writer
# --------------------------------------------------------------------------
class MapBuilder:
    """Collects map sources and layers; `tvr.Network.write` calls `sections`."""

    def __init__(self, compression=COMPRESSION_ZLIB):
        self.sources = []
        self.layers = []
        self.compression = compression

    def add_source(self, name, license="", attribution="", date="", url=""):
        self.sources.append((name, license, attribution, date, url))
        return len(self.sources) - 1

    def add_raster(self, name, kind, grid, col0, row0, values, source=None, classes=(), unit_mm=1000, levels=3):
        """values: rows (north to south) of cells (west to east), None where no data.
        Elevation values are in steps of `unit_mm`; class values are indices into `classes`,
        a list of (code, name, source_code)."""
        assert kind in (ELEVATION, CLASSES) and 1 <= levels <= MAX_LEVELS and grid % 4 ** (levels - 1) == 0
        self.layers.append(dict(name=name, kind=kind, grid=grid, col0=col0, row0=row0, values=values,
                                source=source, classes=list(classes), unit_mm=unit_mm if kind == ELEVATION else 0,
                                levels=levels))

    def add_vectors(self, name, kind, grid, classes, features, source=None, tolerances_m=(1.0, 10.0),
                    keep_at_level=None):
        """features: (class, name, attribute, parts); parts are lists of (lon, lat) in degrees.
        keep_at_level(level, feature) may drop features from coarse levels."""
        assert kind in (LINES, AREAS, POINTS) and 1 <= len(tolerances_m) <= MAX_LEVELS
        assert grid % 4 ** (len(tolerances_m) - 1) == 0
        self.layers.append(dict(name=name, kind=kind, grid=grid, classes=list(classes), features=features,
                                source=source, tolerances=list(tolerances_m), levels=len(tolerances_m),
                                keep=keep_at_level, unit_mm=0))

    # -- rasters
    @staticmethod
    def _overview(lay, k):
        """Level-k cells (4^k level-0 cells per side): dict (col, row) -> value."""
        b = 4 ** k
        out = {}
        vals, col0, row0 = lay["values"], lay["col0"], lay["row0"]
        acc = {}
        for j, rowv in enumerate(vals):
            r = (row0 + j) // b
            for i, v in enumerate(rowv):
                if v is None:
                    continue
                key = ((col0 + i) // b, r)
                acc.setdefault(key, []).append(v)
        for key, vs in acc.items():
            if lay["kind"] == ELEVATION:
                n = len(vs)
                out[key] = (2 * sum(vs) + n) // (2 * n)  # mean, rounded half up
            else:
                counts = {}
                for v in vs:
                    counts[v] = counts.get(v, 0) + 1
                out[key] = min(counts, key=lambda c: (-counts[c], c))  # most frequent, then smallest
        return out

    def _raster_tiles(self, lay, cs):
        tiles = []
        for k in range(lay["levels"]):
            if k == 0:
                cells = {}
                for j, rowv in enumerate(lay["values"]):
                    for i, v in enumerate(rowv):
                        if v is not None:
                            cells[(lay["col0"] + i, lay["row0"] + j)] = v
            else:
                cells = self._overview(lay, k)
            n_k = lay["grid"] // 4 ** k
            by_tile = {}
            for (c, r), v in cells.items():
                by_tile.setdefault((r // TILE, c // TILE), {})[(c % TILE, r % TILE)] = v
            for (tr, tc), tcells in sorted(by_tile.items()):
                vals = [[0] * TILE for _ in range(TILE)]
                mask = [[False] * TILE for _ in range(TILE)]
                for (i, j), v in tcells.items():
                    vals[j][i] = v
                    mask[j][i] = True
                raw, count = encode_raster_tile(lay["kind"], vals, mask)
                tiles.append(dict(level=k, col=tc, row=tr, raw=raw, count=count, box=tile_box(tc, tr, n_k, cs)))
        return tiles

    # -- vectors
    def _vector_tiles(self, lay, net, sidx):
        cs, U = net.cs, net.U
        tiles = []
        for k, tol in enumerate(lay["tolerances"]):
            n_k = lay["grid"] // 4 ** k
            by_tile = {}
            for f in lay["features"]:
                if k > 0 and lay["keep"] is not None and not lay["keep"](k, f):
                    continue
                cls, name, attr, parts = f
                gparts = []
                for pi, part in enumerate(parts):
                    pts = []
                    for lon, lat in part:
                        x, y, _ = net.quantize(lon, lat, None)
                        if not pts or pts[-1] != (x, y):
                            pts.append((x, y))
                    if lay["kind"] == AREAS and len(pts) > 1 and pts[0] == pts[-1]:
                        pts.pop()  # rings are closed implicitly
                    if lay["kind"] != POINTS:
                        if lay["kind"] == AREAS:
                            ring = simplify(pts + [pts[0]], tol, cs)[:-1] if pts else []
                            pts = ring
                        else:
                            pts = simplify(pts, tol, cs)
                    if len(pts) >= {LINES: 2, AREAS: 3, POINTS: 1}[lay["kind"]]:
                        gparts.append(pts[:1] if lay["kind"] == POINTS else pts)
                    elif lay["kind"] == AREAS and pi == 0:
                        gparts = []
                        break  # outer ring vanished: drop the feature
                if not gparts:
                    continue
                xs = [p[0] for pt in gparts for p in pt]
                ys = [p[1] for pt in gparts for p in pt]
                box = (min(xs), min(ys), max(xs), max(ys))
                cx, cy = (box[0] + box[2]) // 2, (box[1] + box[3]) // 2
                col = ((cx + 180 * cs) * n_k) // (TILE * cs)
                row = ((90 * cs - cy) * n_k) // (TILE * cs)
                by_tile.setdefault((row, col), []).append((cls, sidx(name), attr, gparts, box))
            for (row, col), feats in sorted(by_tile.items()):
                # order by class, then along a coarse west-east band for short deltas
                feats.sort(key=lambda f: (f[0], f[4][1] // 2000, f[4][0], f[4][1]))
                box = (min(f[4][0] for f in feats), min(f[4][1] for f in feats),
                       max(f[4][2] for f in feats), max(f[4][3] for f in feats))
                raw = encode_vector_tile(lay["kind"], [f[:4] for f in feats], box, U)
                tiles.append(dict(level=k, col=col, row=row, raw=raw, count=len(feats), box=box))
        return tiles

    def sections(self, net, sidx):
        """Returns (sections before GEOM, sections after GEOM) as (type, bytes, count)."""
        srcs = b"".join(SRCS.pack(sidx(n), sidx(li), sidx(a), sidx(d), sidx(u), 0)
                        for n, li, a, d, u in self.sources)
        mcls, mlay, tiles_all = b"", b"", []
        nclasses = 0
        for li, lay in enumerate(self.layers):
            first_class = nclasses
            for code, cname, scode in lay["classes"]:
                mcls += MCLS.pack(code, sidx(cname), sidx(scode), 0)
                nclasses += 1
            if lay["kind"] in (ELEVATION, CLASSES):
                tiles = self._raster_tiles(lay, net.cs)
            else:
                tiles = self._vector_tiles(lay, net, sidx)
            for t in tiles:
                t["layer"] = li
            first_tile = len(tiles_all)
            tiles_all += tiles
            tols = [0] * MAX_LEVELS
            if lay["kind"] not in (ELEVATION, CLASSES):
                for k, t in enumerate(lay["tolerances"]):
                    tols[k] = rnd(t * 1000)
            mlay += MLAY.pack(lay["kind"], sidx(lay["name"]), 0 if lay["source"] is None else lay["source"] + 1, 0,
                              first_class, len(lay["classes"]), lay["grid"], lay["levels"], first_tile, len(tiles),
                              lay["unit_mm"], 0, *tols)
        # payloads: coarsest levels first, then by layer (SPEC.md 4.14)
        mdat = bytearray()
        order = sorted(range(len(tiles_all)), key=lambda i: (-tiles_all[i]["level"], i))
        for i in order:
            t = tiles_all[i]
            data, t["comp"] = t["raw"], COMPRESSION_NONE
            if self.compression == COMPRESSION_ZLIB:
                z = zlib.compress(t["raw"], 9)
                if len(z) < len(data):  # tiny payloads stay uncompressed
                    data, t["comp"] = z, COMPRESSION_ZLIB
            t["offset"], t["length"] = len(mdat), len(data)
            mdat += data
        mtil = b"".join(MTIL.pack(t["offset"], t["length"], len(t["raw"]), t["layer"], t["level"], t["comp"],
                                  0, t["count"], t["col"], t["row"], 0, *t["box"]) for t in tiles_all)
        before = [(b"SRCS", srcs, len(self.sources)), (b"MLAY", mlay, len(self.layers)),
                  (b"MCLS", mcls, nclasses), (b"MTIL", mtil, len(tiles_all))]
        return before, [(b"MDAT", bytes(mdat), 0)]


# --------------------------------------------------------------------------
# Reader
# --------------------------------------------------------------------------
class MapReader:
    """Map layers of an opened `tvr.Tvr` file."""

    def __init__(self, t):
        self.t = t
        secs = t.map_sections

        def recs(typ):
            data, count = secs.get(typ, (b"", 0))
            st = MAP_RECORDS[typ]
            if len(data) != count * st.size:
                raise MapError(f"section {typ.decode()}: length {len(data)} != {count} x {st.size}")
            return list(st.iter_unpack(data)) if data else []
        self.sources = recs(b"SRCS")
        self.layers = recs(b"MLAY")
        self.classes = recs(b"MCLS")
        self.tiles = recs(b"MTIL")
        self.mdat = secs.get(b"MDAT", (b"", 0))[0]

    def __bool__(self):
        return bool(self.layers)

    def layer_classes(self, li):
        lay = self.layers[li]
        return self.classes[lay[4]:lay[4] + lay[5]]

    def payload(self, ti):
        off, length, raw_len, _layer, _level, comp = self.tiles[ti][:6]
        if off + length > len(self.mdat):
            raise MapError(f"tile {ti}: payload out of bounds")
        data = self.mdat[off:off + length]
        if comp == COMPRESSION_ZLIB:
            if raw_len > MAX_RAW:
                raise MapError(f"tile {ti}: raw_length too large")
            d = zlib.decompressobj()
            raw = d.decompress(data, raw_len + 1)
            if not d.eof or d.unused_data or len(raw) != raw_len:
                raise MapError(f"tile {ti}: zlib stream does not give raw_length bytes")
            return raw
        if comp != COMPRESSION_NONE:
            raise MapError(f"tile {ti}: unknown compression {comp}")
        if raw_len != length:
            raise MapError(f"tile {ti}: raw_length != data_length without compression")
        return data

    def decode(self, ti):
        tile = self.tiles[ti]
        lay = self.layers[tile[3]]
        kind = lay[0]
        raw = self.payload(ti)
        if kind in (ELEVATION, CLASSES):
            vals, mask, count = decode_raster_tile(kind, raw, lay[5])
        else:
            vals = decode_vector_tile(kind, raw, tile[11:15], self.t.U, lay[5], len(self.t.strings))
            count = len(vals)
        if count != tile[7]:
            raise MapError(f"tile {ti}: count {tile[7]} but {count} decoded")
        return vals

    def validate(self):
        """Checks SPEC.md 7 rule 9. Returns per-layer statistics."""
        t = self.t
        ns = len(t.strings)
        for i, s in enumerate(self.sources):
            if any(v >= ns for v in s[:5]):
                raise MapError(f"source {i}: string index out of range")
        for i, c in enumerate(self.classes):
            if c[1] >= ns or c[2] >= ns:
                raise MapError(f"class {i}: string index out of range")
        stats = []
        next_tile = 0
        for li, lay in enumerate(self.layers):
            kind, name, source, _f, fc, cc, grid, nlev, ft, tc, unit, _r, *tols = lay
            if name >= ns:
                raise MapError(f"layer {li}: name out of range")
            if source > len(self.sources):
                raise MapError(f"layer {li}: source out of range")
            if fc + cc > len(self.classes):
                raise MapError(f"layer {li}: classes out of range")
            if not 1 <= nlev <= MAX_LEVELS or grid == 0 or grid % 4 ** (nlev - 1):
                raise MapError(f"layer {li}: bad grid or level count")
            if ft != next_tile or ft + tc > len(self.tiles):
                raise MapError(f"layer {li}: tile range not contiguous")
            next_tile = ft + tc
            if kind not in KIND_NAMES:
                stats.append(dict(layer=li, kind=kind, skipped=True))
                continue
            prev = None
            st = dict(layer=li, kind=kind, name=t.s(name), tiles=tc, bytes=0, raw=0, levels=[0] * nlev)
            for ti in range(ft, ft + tc):
                tile = self.tiles[ti]
                key = (tile[4], tile[9], tile[8])
                if tile[3] != li or tile[4] >= nlev:
                    raise MapError(f"tile {ti}: wrong layer or level")
                if prev is not None and not prev < key:
                    raise MapError(f"tile {ti}: tiles not ordered by level, row, column")
                prev = key
                if kind in (ELEVATION, CLASSES) and tuple(tile[11:15]) != tile_box(tile[8], tile[9], grid // 4 ** tile[4], t.cs):
                    raise MapError(f"tile {ti}: bounding box does not match the tile")
                vals = self.decode(ti)
                if kind not in (ELEVATION, CLASSES):
                    box = tile[11:15]
                    for f in vals:
                        for part in f[3]:
                            for x, y in part:
                                if not (box[0] <= x <= box[2] and box[1] <= y <= box[3]):
                                    raise MapError(f"tile {ti}: point outside the tile's bounding box")
                st["bytes"] += tile[1]
                st["raw"] += tile[2]
                st["levels"][tile[4]] += tile[7]
            stats.append(st)
        if next_tile != len(self.tiles):
            raise MapError("tiles not covered by layers")
        return stats


# --------------------------------------------------------------------------
# Input files: a manifest with ESRI ASCII grids and GeoJSON (`tvr.py map`)
# --------------------------------------------------------------------------
def read_ascii_grid(path):
    """ESRI ASCII grid: returns (header dict, rows of floats or None)."""
    with open(path) as f:
        tokens = f.read().split()
    head, pos = {}, 0
    while pos < len(tokens) and not _is_number(tokens[pos]):
        head[tokens[pos].lower()] = float(tokens[pos + 1])
        pos += 2
    ncols, nrows = int(head["ncols"]), int(head["nrows"])
    nodata = head.get("nodata_value")
    vals = tokens[pos:]
    if len(vals) != ncols * nrows:
        raise MapError(f"{path}: {len(vals)} values for {ncols} x {nrows} cells")
    rows = []
    for j in range(nrows):
        row = []
        for v in vals[j * ncols:(j + 1) * ncols]:
            x = float(v)
            row.append(None if nodata is not None and x == nodata else x)
        rows.append(row)
    return head, rows


def _is_number(t):
    try:
        float(t)
        return True
    except ValueError:
        return False


def grid_origin(head, grid, path):
    """Column and row of the grid's north-west cell on a map grid of `grid` cells per degree."""
    if "xllcenter" in head or "yllcenter" in head:
        raise MapError(f"{path}: use xllcorner and yllcorner")
    size = head["cellsize"]
    if abs(size * grid - 1) > 1e-6:
        raise MapError(f"{path}: cell size {size} is not 1/{grid} degree")
    col = (head["xllcorner"] + 180) * grid
    row = (90 - head["yllcorner"]) * grid - head["nrows"]
    c, r = rnd(col), rnd(row)
    if abs(col - c) > 1e-3 or abs(row - r) > 1e-3:
        raise MapError(f"{path}: corner is not on the 1/{grid} degree grid")
    return c, r


def _class_key(v):
    if isinstance(v, float) and v.is_integer():
        v = int(v)
    return str(v)


def _classes(layer):
    classes, index = [], {}
    for c in layer.get("classes", []):
        index[_class_key(c["value"])] = len(classes)
        code = int(c["code"])
        classes.append((code, c.get("name") or CODES.get(code, ""), str(c.get("source_code", ""))))
    return classes, index


def area_m2(ring):
    """Area of a ring of (lon, lat) in square meters, local approximation."""
    lat0 = ring[0][1]
    kx = 111319.49 * math.cos(math.radians(lat0))
    ky = 110946.26
    a = 0.0
    n = len(ring)
    for i in range(n):
        x1, y1 = ring[i]
        x2, y2 = ring[(i + 1) % n]
        a += (x1 * kx) * (y2 * ky) - (x2 * kx) * (y1 * ky)
    return abs(a) / 2


def read_geojson_features(path, kind, layer, index):
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
    feats = doc["features"] if doc.get("type") == "FeatureCollection" else [doc]
    cprop = layer.get("class_property", "class")
    nprop = layer.get("name_property", "name")
    aprop = layer.get("attribute_property")
    out = []
    for f in feats:
        props = f.get("properties") or {}
        key = _class_key(props.get(cprop))
        if key not in index:
            continue  # classes that the manifest does not list are left out
        name = props.get(nprop) or ""
        attr = int(props.get(aprop) or 0) if aprop else 0
        g = f.get("geometry") or {}
        t, co = g.get("type"), g.get("coordinates")
        if kind == LINES and t in ("LineString", "MultiLineString"):
            parts = [co] if t == "LineString" else co
            out.append((index[key], name, attr, [[(p[0], p[1]) for p in part] for part in parts]))
        elif kind == AREAS and t in ("Polygon", "MultiPolygon"):
            for poly in ([co] if t == "Polygon" else co):
                out.append((index[key], name, attr, [[(p[0], p[1]) for p in ring] for ring in poly]))
        elif kind == POINTS and t in ("Point", "MultiPoint"):
            for p in ([co] if t == "Point" else co):
                out.append((index[key], name, attr, [[(p[0], p[1])]]))
    return out


def load_manifest(path):
    """Reads a map manifest (JSON) and the files it names into a MapBuilder."""
    base = os.path.dirname(os.path.abspath(path))
    with open(path, encoding="utf-8") as f:
        man = json.load(f)
    m = MapBuilder()
    for s in man.get("sources", []):
        m.add_source(s["name"], s.get("license", ""), s.get("attribution", ""), s.get("date", ""), s.get("url", ""))
    kinds = {v: k for k, v in KIND_NAMES.items()}
    for lay in man["layers"]:
        kind = kinds[lay["kind"]]
        file = os.path.join(base, lay["file"])
        source = lay.get("source")
        grid = int(lay["grid"])
        classes, index = _classes(lay)
        if kind in (ELEVATION, CLASSES):
            head, rows = read_ascii_grid(file)
            col0, row0 = grid_origin(head, grid, file)
            if kind == ELEVATION:
                unit = int(lay.get("unit_mm", 1000))
                vals = [[None if v is None else rnd(v * 1000 / unit) for v in row] for row in rows]
            else:
                vals = [[index.get(_class_key(v)) if v is not None else None for v in row] for row in rows]
            m.add_raster(lay["name"], kind, grid, col0, row0, vals, source=source, classes=classes,
                         unit_mm=int(lay.get("unit_mm", 1000)), levels=int(lay.get("levels", 1)))
        else:
            feats = read_geojson_features(file, kind, lay, index)
            drop = {index[_class_key(v)] for v in lay.get("coarse_drop_classes", []) if _class_key(v) in index}
            min_area = float(lay.get("coarse_min_area_m2", 0))

            def keep(k, f, drop=drop, min_area=min_area, kind=kind):
                if f[0] in drop:
                    return False
                return not (kind == AREAS and min_area > 0 and area_m2(f[3][0]) < min_area)
            tols = [float(t) for t in lay.get("tolerances", [0.0])]
            m.add_vectors(lay["name"], kind, grid, classes, feats, source=source, tolerances_m=tols,
                          keep_at_level=keep)
    return m


# --------------------------------------------------------------------------
# Adding a map to an existing file
# --------------------------------------------------------------------------
class _Grid:
    """What MapBuilder needs from tvr.Network: the file's grid."""

    def __init__(self, p):
        self.cs = 10 ** p
        self.U = 360 * self.cs

    def wrap(self, x):
        h = self.U // 2
        while x >= h:
            x -= self.U
        while x < -h:
            x += self.U
        return x

    def quantize(self, lon, lat, ele):
        return (self.wrap(rnd(lon * self.cs)), rnd(lat * self.cs), 0)


def attach(buf, builder):
    """Returns the bytes of the file `buf` with the map of `builder`, replacing any map it has.

    The trail sections are copied unchanged; only STRS grows by the map's strings.
    The result equals what tvr.Network.write gives with the same map.
    """
    head = struct.unpack_from("<8sHHIIbbHIIQ4iII", buf, 0)
    p, nsec, toff = head[5], head[8], head[10]
    secs = []
    for i in range(nsec):
        typ, flags, off, length, crc, count = struct.unpack_from("<4sIQQII", buf, toff + 32 * i)
        secs.append([typ, flags, bytes(buf[off:off + length]), count])
    strs = next(s for s in secs if s[0] == b"STRS")[2]
    n = struct.unpack_from("<I", strs, 0)[0]
    offs = struct.unpack_from(f"<{n + 1}I", strs, 4)
    base = 4 * (n + 2)
    strings = [strs[base + offs[i]:base + offs[i + 1]].decode("utf-8") for i in range(n)]
    index = {}
    for i, s in enumerate(strings):
        index.setdefault(s, i)

    def sidx(s):
        s = s or ""
        if s not in index:
            index[s] = len(strings)
            strings.append(s)
        return index[s]
    before, after = builder.sections(_Grid(p), sidx)
    enc = [s.encode("utf-8") for s in strings]
    o = [0]
    for e in enc:
        o.append(o[-1] + len(e))
    new_strs = struct.pack("<I", len(enc)) + struct.pack(f"<{len(o)}I", *o) + b"".join(enc)
    kept = [s for s in secs if s[0] not in MAP_SECTIONS]
    out = []
    for typ, flags, data, count in kept:
        if typ == b"GEOM":
            continue
        out.append((typ, flags, new_strs if typ == b"STRS" else data, count))
    geom = next(s for s in secs if s[0] == b"GEOM")
    out += [(t, 0, d, c) for t, d, c in before] + [(b"GEOM", geom[1], geom[2], geom[3])]
    out += [(t, 0, d, c) for t, d, c in after]
    pos = 64 + 32 * len(out)
    table, body = b"", bytearray()
    for typ, flags, data, count in out:
        pad = (-pos) % 8
        body += b"\0" * pad
        pos += pad
        table += struct.pack("<4sIQQII", typ, flags, pos, len(data), zlib.crc32(data) & 0xFFFFFFFF, count)
        body += data
        pos += len(data)
    hdr = bytearray(buf[:64])
    struct.pack_into("<I", hdr, 24, len(out))
    struct.pack_into("<Q", hdr, 32, 64)
    struct.pack_into("<I", hdr, 60, zlib.crc32(bytes(hdr[:60]) + table) & 0xFFFFFFFF)
    return bytes(hdr) + table + bytes(body)
