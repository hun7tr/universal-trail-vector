#!/usr/bin/env python3
"""Universal Trail Vector (.tvr) prototype.

Non-normative. Written to check that SPEC.md is complete and implementable and
to produce test files. Pure Python standard library, not optimized for speed.

Usage:
  tvr.py convert IN.gpx OUT.tvr [--precision 5] [--elevation-precision 0]
                 [--simplify 1.0] [--levels 160,640,2560] [--chunk 1024]
  tvr.py info FILE.tvr [--compare SOURCE.gpx]
  tvr.py togpx FILE.tvr OUT.gpx [--level 0]
  tvr.py map FILE.tvr MANIFEST.json OUT.tvr   (add map layers, see tvrmap.py)
"""
import argparse
import math
import os
import struct
import sys
import xml.etree.ElementTree as ET
import zlib
from xml.sax.saxutils import escape, quoteattr

# --------------------------------------------------------------------------
# Binary layout (SPEC.md sections 3 and 4)
# --------------------------------------------------------------------------
MAGIC = b"\x89TVR\r\n\x1a\n"
VERSION = (0, 2)
READABLE_MINOR = (1, 2)  # draft versions this reader understands (SPEC.md 3.1)
HEADER = struct.Struct("<8sHHIIbbHIIQ4iII")  # 64 bytes
SECTION = struct.Struct("<4sIQQII")  # 32
NODE = struct.Struct("<QiiiI")  # 24
EDGE = struct.Struct("<QIIIIQIIII4i")  # 64
ROUT = struct.Struct("<QIIIIIIQII")  # 48
LEVL = struct.Struct("<IIII")  # 16
CHNK = struct.Struct("<QIIIIiiiIQ4i")  # 64
TAGS = struct.Struct("<IIII")  # 16
RTEL = struct.Struct("<I")  # 4
for _s, _n in ((HEADER, 64), (SECTION, 32), (NODE, 24), (EDGE, 64), (ROUT, 48),
               (LEVL, 16), (CHNK, 64), (TAGS, 16)):
    assert _s.size == _n, (_s.format, _s.size)

RECORDS = {b"NODE": NODE, b"EDGE": EDGE, b"ROUT": ROUT, b"RTEL": RTEL,
           b"LEVL": LEVL, b"CHNK": CHNK, b"TAGS": TAGS}
REQUIRED = [b"STRS", b"NODE", b"EDGE", b"ROUT", b"RTEL", b"LEVL", b"CHNK", b"GEOM"]
# Map layers (SPEC.md 1.6): not critical, decoded by tvrmap.py
MAP_SECTIONS = {b"SRCS", b"MLAY", b"MCLS", b"MTIL", b"MDAT"}
NONCRITICAL = {b"TAGS"} | MAP_SECTIONS
FLAG_ELEVATION = 1
KIND_FILE, KIND_NODE, KIND_EDGE, KIND_ROUTE = 0, 1, 2, 3
# route roles (SPEC.md 4.6)
ROLE_NONE, ROLE_MAIN, ROLE_DETOUR, ROLE_TERMINUS, ROLE_ACCESS, ROLE_SECTION, ROLE_GROUP = range(7)
ROLE_NAMES = {ROLE_MAIN: "main", ROLE_DETOUR: "detour", ROLE_TERMINUS: "terminus", ROLE_ACCESS: "access",
              ROLE_SECTION: "section", ROLE_GROUP: "group"}
ENTRY_REVERSED, ENTRY_GAP = 1, 2
MAX_SEGMENT_M = 1000.0

# --------------------------------------------------------------------------
# Geodesy (SPEC.md section 6)
# --------------------------------------------------------------------------
WGS84_A = 6378137.0
WGS84_F = 1 / 298.257223563
WGS84_E2 = WGS84_F * (2 - WGS84_F)


def rnd(x):
    """Round half up. Used everywhere so that other implementations can match bytes."""
    return math.floor(x + 0.5)


def norm(dx, dy, dz=0.0):
    return math.sqrt(dx * dx + dy * dy + dz * dz)


def segment_distance(lon1, lat1, lon2, lat2):
    """Normative segment distance in meters; inputs in degrees."""
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dl = math.radians(lon2 - lon1)
    if dl >= math.pi:
        dl -= 2 * math.pi
    elif dl < -math.pi:
        dl += 2 * math.pi
    pm = (p1 + p2) / 2
    s = math.sin(pm)
    w = 1 - WGS84_E2 * s * s
    m = WGS84_A * (1 - WGS84_E2) / (w * math.sqrt(w))
    n = WGS84_A / math.sqrt(w)
    return norm((p2 - p1) * m, dl * n * math.cos(pm))


def ecef(lon, lat, h=0.0):
    p, l = math.radians(lat), math.radians(lon)
    sp, cp = math.sin(p), math.cos(p)
    n = WGS84_A / math.sqrt(1 - WGS84_E2 * sp * sp)
    return ((n + h) * cp * math.cos(l),
            (n + h) * cp * math.sin(l),
            (n * (1 - WGS84_E2) + h) * sp)


def point_segment_3d(p, a, b):
    ax, ay, az = a
    dx, dy, dz = b[0] - ax, b[1] - ay, b[2] - az
    l2 = dx * dx + dy * dy + dz * dz
    t = 0.0 if l2 == 0 else max(0.0, min(1.0, ((p[0] - ax) * dx + (p[1] - ay) * dy + (p[2] - az) * dz) / l2))
    return norm(p[0] - (ax + t * dx), p[1] - (ay + t * dy), p[2] - (az + t * dz)), t


def dp_importance(pts, max_chord=None):
    """Douglas-Peucker importance per vertex (SPEC.md 8.1).

    keep(tol) = [i for i, v in enumerate(imp) if v > tol] gives the same
    result as classic Douglas-Peucker with tolerance tol, and results for
    larger tolerances are subsets of results for smaller ones.
    With max_chord, chords longer than max_chord are always split.
    """
    n = len(pts)
    imp = [0.0] * n
    imp[0] = imp[-1] = math.inf
    stack = [(0, n - 1, math.inf)]
    while stack:
        i, j, cap = stack.pop()
        if j - i < 2:
            continue
        best, bk = -1.0, i + 1
        for k in range(i + 1, j):
            d, _ = point_segment_3d(pts[k], pts[i], pts[j])
            if d > best:
                best, bk = d, k
        a, b = pts[i], pts[j]
        if max_chord is not None and norm(b[0] - a[0], b[1] - a[1], b[2] - a[2]) > max_chord:
            best = math.inf
        e = min(best, cap)
        imp[bk] = e
        stack.append((i, bk, e))
        stack.append((bk, j, e))
    return imp


# --------------------------------------------------------------------------
# Varints (SPEC.md section 5)
# --------------------------------------------------------------------------
def zigzag(n):
    return ((n << 1) ^ (n >> 31)) & 0xFFFFFFFF


def unzigzag(u):
    return (u >> 1) ^ -(u & 1)


def put_varint(out, u):
    while u >= 0x80:
        out.append((u & 0x7F) | 0x80)
        u >>= 7
    out.append(u)


def get_varint(buf, pos):
    result = shift = 0
    for i in range(5):
        b = buf[pos + i]
        result |= (b & 0x7F) << shift
        if b < 0x80:
            return result, pos + i + 1
        shift += 7
    raise ValueError("varint longer than 5 bytes")


# --------------------------------------------------------------------------
# Writer
# --------------------------------------------------------------------------
M64 = 0xFFFFFFFFFFFFFFFF


def stable_id(*parts, taken):
    """Deterministic 64-bit id: FNV-1a over the parts, then the SplitMix64 finalizer."""
    h = 0xCBF29CE484222325
    for p in parts:
        for byte in (p if isinstance(p, bytes) else str(p).encode()):
            h = ((h ^ byte) * 0x100000001B3) & M64
    h ^= h >> 30
    h = (h * 0xBF58476D1CE4E5B9) & M64
    h ^= h >> 27
    h = (h * 0x94D049BB133111EB) & M64
    h ^= h >> 31
    v = h
    while v == 0 or v in taken:
        v = (v * 6364136223846793005 + 1442695040888963407) & M64
    taken.add(v)
    return v


class Network:
    """In-memory trail network that serializes to .tvr."""

    def __init__(self, precision=5, elevation_precision=0, has_elevation=True):
        assert 5 <= precision <= 7 and 0 <= elevation_precision <= 2
        self.p, self.q, self.has_z = precision, elevation_precision, has_elevation
        self.cs = 10 ** precision  # grid units per degree
        self.zs = 10 ** elevation_precision  # elevation units per meter
        self.U = 360 * self.cs
        self.nodes = []  # [x, y, z]
        self.node_at = {}
        self.edges = []  # dict(start, end, name, pts=[(x,y,z)], tags)
        self.routes = []  # dict(name, entries=[(edge, rev[, gap])], alternate_of, role, part_of, tags)
        self.tags = {}
        self.map = None  # a tvrmap.MapBuilder, written as map layers

    # -- geometry helpers
    def wrap(self, x):
        h = self.U // 2
        while x >= h:
            x -= self.U
        while x < -h:
            x += self.U
        return x

    def quantize(self, lon, lat, ele):
        x = self.wrap(rnd(lon * self.cs))
        y = rnd(lat * self.cs)
        z = rnd(ele * self.zs) if (self.has_z and ele is not None) else 0
        return (x, y, z)

    def deg(self, v):
        return (v[0] / self.cs, v[1] / self.cs, v[2] / self.zs)

    def seg_m(self, a, b):
        return segment_distance(a[0] / self.cs, a[1] / self.cs, b[0] / self.cs, b[1] / self.cs)

    def node_for(self, v):
        key = (v[0], v[1])
        if key not in self.node_at:
            self.node_at[key] = len(self.nodes)
            self.nodes.append(list(v))
        return self.node_at[key]

    # -- building
    def add_line(self, lonlatele, name="", simplify_m=1.0):
        """Add a polyline as an edge. Returns the edge index or None."""
        pts = []
        for lon, lat, ele in lonlatele:
            v = self.quantize(lon, lat, ele)
            if pts and pts[-1][:2] == v[:2]:
                continue
            pts.append(v)
        if len(pts) < 2:
            return None
        # densify segments longer than MAX_SEGMENT_M (SPEC.md section 6)
        dense = [pts[0]]
        for a, b in zip(pts, pts[1:]):
            d = self.seg_m(a, b)
            if d > MAX_SEGMENT_M:
                k = math.ceil(d / MAX_SEGMENT_M)
                dxw = self.wrap(b[0] - a[0])
                for i in range(1, k):
                    t = i / k
                    v = (self.wrap(a[0] + rnd(dxw * t)), a[1] + rnd((b[1] - a[1]) * t),
                         a[2] + rnd((b[2] - a[2]) * t))
                    if v[:2] != dense[-1][:2]:
                        dense.append(v)
            if b[:2] != dense[-1][:2]:
                dense.append(b)
        pts = dense
        if simplify_m > 0 and len(pts) > 2:
            xyz = [ecef(*self.deg(v)) if self.has_z else ecef(*self.deg(v)[:2]) for v in pts]
            imp = dp_importance(xyz, max_chord=MAX_SEGMENT_M)
            pts = [v for v, s in zip(pts, imp) if s > simplify_m]
        s = self.node_for(pts[0])
        e = self.node_for(pts[-1])
        # endpoints must equal their nodes, including elevation
        pts[0] = tuple(self.nodes[s])
        pts[-1] = tuple(self.nodes[e])
        self.edges.append(dict(start=s, end=e, name=name, pts=pts, tags={}))
        return len(self.edges) - 1

    def add_route(self, name, entries, alternate_of=None, tags=None, role=ROLE_NONE, part_of=None):
        """Entries are (edge, reversed) or (edge, reversed, gap); gap=True means the entry does
        not continue where the previous one ended (SPEC.md 4.5). A group (role 6) has no entries."""
        ents = [(e[0], bool(e[1]), bool(e[2]) if len(e) > 2 else False) for e in entries]
        assert 0 <= role <= 15, role
        assert (role == ROLE_GROUP) == (not ents), "a group has no entries, every other route has some"
        assert not ents or not ents[0][2], "the first entry of a route cannot have a gap"
        self.routes.append(dict(name=name, entries=ents, alternate_of=alternate_of, role=role,
                                part_of=part_of, tags=dict(tags or {})))
        return len(self.routes) - 1

    # -- serialization
    def write(self, path, levels_m=(160, 640, 2560), chunk=1024, simplify_m=1.0,
              ascent_threshold_m=5.0):
        assert 2 <= chunk <= 65536
        strings, string_index = [""], {"": 0}

        def sidx(s):
            s = s or ""
            if s not in string_index:
                string_index[s] = len(strings)
                strings.append(s)
            return string_index[s]

        # levels: run DP once per edge on level-0 vertices (2D, on the ellipsoid)
        per_edge_imp = []
        for e in self.edges:
            pts2 = [ecef(*self.deg(v)[:2]) for v in e["pts"]]
            per_edge_imp.append(dp_importance(pts2) if len(pts2) > 2 else [math.inf] * len(pts2))
        level_tols = [simplify_m]
        level_idx = [[list(range(len(e["pts"]))) for e in self.edges]]
        for tol in levels_m:
            idx = [[i for i, s in enumerate(imp) if s > tol] for imp in per_edge_imp]
            if sum(map(len, idx)) >= 0.8 * sum(map(len, level_idx[-1])):
                continue  # hardly removes vertices: skip this level
            level_tols.append(tol)
            level_idx.append(idx)

        # distances on level 0
        cum = []
        for e in self.edges:
            c = [0.0]
            for a, b in zip(e["pts"], e["pts"][1:]):
                c.append(c[-1] + self.seg_m(a, b))
            cum.append(c)

        def ascent_descent(zs):
            up = down = 0.0
            ref = zs[0]
            for z in zs[1:]:
                if z - ref >= ascent_threshold_m:
                    up += z - ref
                    ref = z
                elif ref - z >= ascent_threshold_m:
                    down += ref - z
                    ref = z
            return rnd(up * 10), rnd(down * 10)

        def bbox(vs):
            xs = [v[0] for v in vs]
            ys = [v[1] for v in vs]
            return (min(xs), min(ys), max(xs), max(ys))

        taken_n, taken_e, taken_r = set(), set(), set()
        node_ids = [stable_id(b"node", struct.pack("<ii", n[0], n[1]), taken=taken_n) for n in self.nodes]
        edge_ids = []
        edge_ad = []
        for e in self.edges:
            edge_ids.append(stable_id(b"edge", b"".join(struct.pack("<iii", *v) for v in e["pts"]),
                                      taken=taken_e))
            edge_ad.append(ascent_descent([v[2] / self.zs for v in e["pts"]]) if self.has_z else (0, 0))

        # chunks: coarsest level first in GEOM (SPEC.md 8.4)
        chunk_recs = [[] for _ in level_tols]
        payloads = [[] for _ in level_tols]
        for li in range(len(level_tols)):
            for ei, e in enumerate(self.edges):
                idx = level_idx[li][ei]
                n = len(idx)
                start = 0
                while True:
                    end = min(start + chunk - 1, n - 1)
                    vs = [e["pts"][i] for i in idx[start:end + 1]]
                    out = bytearray()
                    for a, b in zip(vs, vs[1:]):
                        put_varint(out, zigzag(self.wrap(b[0] - a[0])))
                        put_varint(out, zigzag(b[1] - a[1]))
                        if self.has_z:
                            put_varint(out, zigzag(b[2] - a[2]))
                    anchor = vs[0]
                    chunk_recs[li].append(dict(edge=ei, first=start, count=len(vs), anchor=anchor,
                                               start_mm=rnd(cum[ei][idx[start]] * 1000),
                                               bbox=bbox(vs), payload=bytes(out)))
                    if end == n - 1:
                        break
                    start = end
        geom = bytearray()
        for li in reversed(range(len(level_tols))):
            for c in chunk_recs[li]:
                c["offset"] = len(geom)
                geom += c["payload"]

        # tables
        node_tab = b"".join(NODE.pack(node_ids[i], n[0], n[1], n[2], 0) for i, n in enumerate(self.nodes))
        edge_tab = b""
        for ei, e in enumerate(self.edges):
            edge_tab += EDGE.pack(edge_ids[ei], e["start"], e["end"], sidx(e["name"]), 0,
                                  rnd(cum[ei][-1] * 1000), edge_ad[ei][0], edge_ad[ei][1],
                                  len(e["pts"]), 0, *bbox(e["pts"]))
        rtel = []
        rout_tab = b""
        for r in self.routes:
            first = len(rtel)
            length = up = down = 0
            for ei, rev, gap in r["entries"]:
                rtel.append((ei << 2) | (ENTRY_GAP if gap else 0) | (ENTRY_REVERSED if rev else 0))
                length += rnd(cum[ei][-1] * 1000)
                a, d = edge_ad[ei]
                up, down = (up + d, down + a) if rev else (up + a, down + d)
            rid = stable_id(b"route", r["name"].encode(),
                            b"".join(struct.pack("<QB", edge_ids[ei], (2 if gap else 0) | (1 if rev else 0))
                                     for ei, rev, gap in r["entries"]),
                            taken=taken_r)
            alt = 0 if r["alternate_of"] is None else r["alternate_of"] + 1
            part = 0 if r["part_of"] is None else r["part_of"] + 1
            rout_tab += ROUT.pack(rid, sidx(r["name"]), r["role"], alt, first, len(r["entries"]), part,
                                  length, up, down)
        rtel_tab = b"".join(RTEL.pack(v) for v in rtel)
        levl_tab = b""
        chnk_tab = b""
        nchunks = 0
        for li, tol in enumerate(level_tols):
            levl_tab += LEVL.pack(rnd(tol * 1000), nchunks, len(chunk_recs[li]), 0)
            for c in chunk_recs[li]:
                chnk_tab += CHNK.pack(c["offset"], len(c["payload"]), c["edge"], c["first"], c["count"],
                                      c["anchor"][0], c["anchor"][1], c["anchor"][2], 0, c["start_mm"],
                                      *c["bbox"])
            nchunks += len(chunk_recs[li])

        tag_rows = []
        for k, v in self.tags.items():
            tag_rows.append((KIND_FILE, 0, sidx(k), sidx(v)))
        for ei, e in enumerate(self.edges):
            for k, v in e["tags"].items():
                tag_rows.append((KIND_EDGE, ei, sidx(k), sidx(v)))
        for ri, r in enumerate(self.routes):
            for k, v in r["tags"].items():
                tag_rows.append((KIND_ROUTE, ri, sidx(k), sidx(v)))
        tag_rows.sort()
        tags_tab = b"".join(TAGS.pack(*t) for t in tag_rows)

        map_before, map_after = self.map.sections(self, sidx) if self.map else ([], [])

        enc = [s.encode("utf-8") for s in strings]
        offs = [0]
        for s in enc:
            offs.append(offs[-1] + len(s))
        strs = struct.pack("<I", len(enc)) + struct.pack(f"<{len(offs)}I", *offs) + b"".join(enc)

        sections = [(b"STRS", strs, 0), (b"TAGS", tags_tab, len(tag_rows)),
                    (b"NODE", node_tab, len(self.nodes)), (b"EDGE", edge_tab, len(self.edges)),
                    (b"ROUT", rout_tab, len(self.routes)), (b"RTEL", rtel_tab, len(rtel)),
                    (b"LEVL", levl_tab, len(level_tols)), (b"CHNK", chnk_tab, nchunks)]
        sections += map_before + [(b"GEOM", bytes(geom), 0)] + map_after
        table_off = HEADER.size
        pos = table_off + SECTION.size * len(sections)
        entries, body = [], bytearray()
        for typ, data, count in sections:
            pad = (-pos) % 8
            body += b"\0" * pad
            pos += pad
            flags = 0 if typ in NONCRITICAL else 1
            entries.append(SECTION.pack(typ, flags, pos, len(data), zlib.crc32(data) & 0xFFFFFFFF, count))
            body += data
            pos += len(data)
        all_pts = [v for e in self.edges for v in e["pts"]]
        hdr = HEADER.pack(MAGIC, VERSION[0], VERSION[1], HEADER.size,
                          FLAG_ELEVATION if self.has_z else 0, self.p, self.q, 0, len(sections), 0,
                          table_off, *bbox(all_pts), 0, 0)
        table = b"".join(entries)
        hdr = hdr[:60] + struct.pack("<I", zlib.crc32(hdr[:60] + table) & 0xFFFFFFFF)
        data = hdr + table + bytes(body)
        with open(path, "wb") as f:
            f.write(data)
        return len(data)


# --------------------------------------------------------------------------
# GPX input
# --------------------------------------------------------------------------
def local(tag):
    return tag.rsplit("}", 1)[-1]


def child(el, name):
    for c in el:
        if local(c.tag) == name:
            return c
    return None


def children(el, name):
    return [c for c in el if local(c.tag) == name]


def read_gpx(path):
    """Returns (metadata dict, [(name, [(lon, lat, ele|None)])], creator)."""
    root = ET.parse(path).getroot()
    meta = {}
    md = child(root, "metadata")
    if md is not None:
        for key in ("name", "desc"):
            c = child(md, key)
            if c is not None and c.text:
                meta[key] = c.text.strip()
        cp = child(md, "copyright")
        if cp is not None:
            if cp.get("author"):
                meta["attribution"] = cp.get("author")
            lic = child(cp, "license")
            if lic is not None and lic.text:
                meta["license"] = lic.text.strip()
    lines = []

    def pts_of(el, ptname):
        out = []
        for p in children(el, ptname):
            ele = child(p, "ele")
            out.append((float(p.get("lon")), float(p.get("lat")),
                        float(ele.text) if ele is not None and ele.text else None))
        return out

    for trk in children(root, "trk"):
        nm = child(trk, "name")
        name = nm.text.strip() if nm is not None and nm.text else ""
        segs = children(trk, "trkseg")
        for i, seg in enumerate(segs):
            lines.append((name if len(segs) == 1 else f"{name} ({i + 1})", pts_of(seg, "trkpt")))
    for rte in children(root, "rte"):
        nm = child(rte, "name")
        lines.append((nm.text.strip() if nm is not None and nm.text else "", pts_of(rte, "rtept")))
    return meta, lines, root.get("creator", "")


def convert(args):
    meta, lines, creator = read_gpx(args.input)
    has_z = all(p[2] is not None for _, pts in lines for p in pts) and any(pts for _, pts in lines)
    net = Network(args.precision, args.elevation_precision, has_z)
    edges = []
    for name, pts in lines:
        ei = net.add_line(pts, name, simplify_m=args.simplify)
        if ei is None:
            print(f"warning: skipped line {name!r} with fewer than 2 distinct points", file=sys.stderr)
        else:
            edges.append(ei)
    # chain consecutive lines into routes where they connect
    groups = []
    for ei in edges:
        if groups and net.edges[groups[-1][-1]]["end"] == net.edges[ei]["start"]:
            groups[-1].append(ei)
        else:
            groups.append([ei])
    for g in groups:
        name = meta.get("name") if len(groups) == 1 and meta.get("name") else net.edges[g[0]]["name"]
        net.add_route(name, [(ei, False) for ei in g])
    for k_src, k_dst in (("name", "name"), ("desc", "description"), ("attribution", "attribution"),
                         ("license", "license")):
        if meta.get(k_src):
            net.tags[k_dst] = meta[k_src]
    net.tags["source"] = "GPX" + (f" (creator: {creator})" if creator else "")
    net.tags["generator"] = "Universal Trail Vector prototype (tools/prototype/tvr.py)"
    levels = [float(v) for v in args.levels.split(",") if v.strip()] if args.levels else []
    size = net.write(args.output, levels_m=levels, chunk=args.chunk, simplify_m=args.simplify)
    print(f"wrote {args.output}: {size} bytes")


# --------------------------------------------------------------------------
# Reader and validator
# --------------------------------------------------------------------------
class TvrError(Exception):
    pass


class Tvr:
    def __init__(self, path):
        self.path = path
        with open(path, "rb") as f:
            self.buf = f.read()
        self.warnings = []
        self._parse()

    def _parse(self):
        b = self.buf
        if len(b) < HEADER.size:
            raise TvrError("file shorter than header")
        h = HEADER.unpack_from(b, 0)
        (magic, vmaj, vmin, hsize, flags, p, q, _r1, nsec, _r2, toff, *rest) = h
        self.bbox = tuple(rest[:4])
        if magic != MAGIC:
            raise TvrError("bad magic")
        if vmaj != VERSION[0]:
            raise TvrError(f"unsupported major version {vmaj}")
        if hsize != 64:
            raise TvrError("bad header size")
        table_end = toff + nsec * SECTION.size
        if toff < HEADER.size or table_end > len(b):
            raise TvrError("section table out of bounds")
        if struct.unpack_from("<I", b, 60)[0] != zlib.crc32(b[:60] + b[toff:table_end]) & 0xFFFFFFFF:
            raise TvrError("header CRC mismatch")
        if not (5 <= p <= 7 and 0 <= q <= 2):
            raise TvrError("precision out of range")
        if vmaj == 0 and vmin not in READABLE_MINOR:
            raise TvrError(f"unsupported draft version 0.{vmin}")
        self.version = (vmaj, vmin)
        self.has_z = bool(flags & FLAG_ELEVATION)
        self.p, self.q = p, q
        self.cs, self.zs, self.U = 10 ** p, 10 ** q, 360 * 10 ** p
        self.sections = {}
        self.map_sections = {}
        spans = []
        for i in range(nsec):
            typ, sflags, off, length, crc, count = SECTION.unpack_from(b, toff + i * SECTION.size)
            if typ in self.sections:
                raise TvrError(f"duplicate section {typ!r}")
            if off % 8:
                raise TvrError(f"section {typ!r} not 8-byte aligned")
            if off + length > len(b):
                raise TvrError(f"section {typ!r} out of bounds")
            data = b[off:off + length]
            if zlib.crc32(data) & 0xFFFFFFFF != crc:
                raise TvrError(f"CRC mismatch in {typ!r}")
            if typ in MAP_SECTIONS:
                self.map_sections[typ] = (data, count)
                spans.append((off, off + length, typ))
                continue
            known = typ in RECORDS or typ in (b"STRS", b"GEOM")
            if not known:
                if sflags & 1:
                    raise TvrError(f"unknown critical section {typ!r}")
                self.warnings.append(f"ignored unknown section {typ!r}")
                continue
            if typ in RECORDS:
                rs = RECORDS[typ].size
                if length != count * rs:
                    raise TvrError(f"section {typ!r}: length {length} != {count} x {rs}")
            self.sections[typ] = (data, count, sflags)
            spans.append((off, off + length, typ))
        spans.sort()
        for (a0, a1, ta), (b0, b1, tb) in zip(spans, spans[1:]):
            if b0 < a1:
                raise TvrError(f"sections {ta!r} and {tb!r} overlap")
        for typ in REQUIRED:
            if typ not in self.sections:
                raise TvrError(f"missing required section {typ!r}")

        def recs(typ):
            data, count, _ = self.sections.get(typ, (b"", 0, 0))
            return [r for r in RECORDS[typ].iter_unpack(data)] if data else []

        sdata = self.sections[b"STRS"][0]
        n = struct.unpack_from("<I", sdata, 0)[0]
        offs = struct.unpack_from(f"<{n + 1}I", sdata, 4)
        base = 4 * (n + 2)
        if offs[0] != 0 or (n >= 1 and offs[1] != 0):
            raise TvrError("string 0 must be empty")
        if any(a > c for a, c in zip(offs, offs[1:])) or base + offs[-1] != len(sdata):
            raise TvrError("bad string offsets")
        self.strings = [sdata[base + offs[i]:base + offs[i + 1]].decode("utf-8") for i in range(n)]
        self.tags = recs(b"TAGS")
        self.nodes = recs(b"NODE")
        self.edges = recs(b"EDGE")
        self.routes = recs(b"ROUT")
        # (edge index, reversed, gap before) per RTEL entry; 0.1 had no gap bit
        if vmin == 1:
            self.entries = [(v >> 1, v & 1, False) for (v,) in recs(b"RTEL")]
        else:
            self.entries = [(v >> 2, v & ENTRY_REVERSED, bool(v & ENTRY_GAP)) for (v,) in recs(b"RTEL")]
        self.levels = recs(b"LEVL")
        self.chunks = recs(b"CHNK")
        self.geom = self.sections[b"GEOM"][0]

    def role(self, r):
        """Route role (SPEC 4.6); 0.1 files and unknown values give ROLE_NONE."""
        role = r[2] & 0xF if self.version[1] >= 2 else ROLE_NONE
        return role if role <= ROLE_GROUP else ROLE_NONE

    def part_of(self, r):
        return r[6] - 1 if self.version[1] >= 2 and r[6] else None

    def route_entries(self, r):
        return self.entries[r[4]:r[4] + r[5]]

    def s(self, i):
        if i >= len(self.strings):
            raise TvrError(f"string index {i} out of range")
        return self.strings[i]

    def wrap(self, x):
        h = self.U // 2
        while x >= h:
            x -= self.U
        while x < -h:
            x += self.U
        return x

    def decode_chunk(self, c):
        off, length, _edge, _first, count, ax, ay, az = c[:8]
        if off + length > len(self.geom):
            raise TvrError("chunk payload out of bounds")
        buf = self.geom[off:off + length]
        x, y, z = ax, ay, az
        out = [(x, y, z)]
        pos = 0
        for _ in range(count - 1):
            u, pos = get_varint(buf, pos)
            x = self.wrap(x + unzigzag(u))
            u, pos = get_varint(buf, pos)
            y = y + unzigzag(u)
            if self.has_z:
                u, pos = get_varint(buf, pos)
                z = z + unzigzag(u)
            out.append((x, y, z))
        if pos != length:
            raise TvrError(f"chunk uses {pos} of {length} bytes")
        return out

    def edge_vertices(self, level):
        """Decoded vertices per edge at a level, checking chunk rules (SPEC 4.8)."""
        tol, first, count, _ = self.levels[level]
        verts = [None] * len(self.edges)
        prev_key = None
        for ci in range(first, first + count):
            c = self.chunks[ci]
            ei, fv = c[2], c[3]
            if ei >= len(self.edges):
                raise TvrError("chunk edge index out of range")
            key = (ei, fv)
            if prev_key is not None and key <= prev_key:
                raise TvrError("chunks not ordered by edge, first_vertex")
            prev_key = key
            if c[4] < 2 or c[4] > 65536:
                raise TvrError("chunk vertex_count out of range")
            vs = self.decode_chunk(c)
            bb = (min(v[0] for v in vs), min(v[1] for v in vs), max(v[0] for v in vs), max(v[1] for v in vs))
            if tuple(c[10:14]) != bb:
                raise TvrError(f"chunk {ci}: bbox mismatch")
            if verts[ei] is None:
                if fv != 0:
                    raise TvrError(f"edge {ei} level {level}: first chunk does not start at vertex 0")
                verts[ei] = vs
            else:
                if fv != len(verts[ei]) - 1 or verts[ei][-1] != vs[0]:
                    raise TvrError(f"edge {ei} level {level}: chunks do not overlap by one vertex")
                verts[ei] += vs[1:]
        for ei, e in enumerate(self.edges):
            vs = verts[ei]
            if vs is None:
                raise TvrError(f"edge {ei} missing at level {level}")
            sn, en = self.nodes[e[1]], self.nodes[e[2]]
            if vs[0] != tuple(sn[1:4]) or vs[-1] != tuple(en[1:4]):
                raise TvrError(f"edge {ei} level {level}: ends do not match nodes")
        return verts

    def seg_m(self, a, b):
        return segment_distance(a[0] / self.cs, a[1] / self.cs, b[0] / self.cs, b[1] / self.cs)

    def validate(self):
        """Checks SPEC.md section 7. Returns decoded vertices per level."""
        for kind, items in (("node", self.nodes), ("edge", self.edges), ("route", self.routes)):
            ids = [r[0] for r in items]
            if 0 in ids or len(set(ids)) != len(ids):
                raise TvrError(f"{kind} ids must be unique and non-zero")
        for e in self.edges:
            if e[1] >= len(self.nodes) or e[2] >= len(self.nodes):
                raise TvrError("edge node index out of range")
            self.s(e[3])
            if e[4] & 0xF != 0:
                self.warnings.append("edge with unknown geometry_kind")
        for t in self.tags:
            self.s(t[2]), self.s(t[3])
        if [t[:3] for t in self.tags] != sorted(t[:3] for t in self.tags):
            raise TvrError("TAGS not sorted by (kind, index, key)")
        # levels
        if not self.levels:
            raise TvrError("no levels")
        expect = 0
        for li, lv in enumerate(self.levels):
            if li and lv[0] < self.levels[li - 1][0]:
                raise TvrError("levels not ordered by tolerance")
            if lv[1] != expect:
                raise TvrError("level chunk ranges not contiguous")
            expect += lv[2]
        if expect != len(self.chunks):
            raise TvrError("chunks not covered by levels")
        levels = [self.edge_vertices(li) for li in range(len(self.levels))]
        # level 0 counts, distances, nesting
        cum0 = []
        for ei, e in enumerate(self.edges):
            vs = levels[0][ei]
            if len(vs) != e[8]:
                raise TvrError(f"edge {ei}: vertex_count {e[8]} != {len(vs)}")
            c = [0.0]
            for a, b in zip(vs, vs[1:]):
                if a[:2] == b[:2]:
                    self.warnings.append(f"edge {ei}: zero-length segment")
                d = self.seg_m(a, b)
                if d > MAX_SEGMENT_M:
                    self.warnings.append(f"edge {ei}: level-0 segment of {d:.0f} m (> 1 km)")
                c.append(c[-1] + d)
            cum0.append(c)
            if abs(rnd(c[-1] * 1000) - e[5]) > 1:
                raise TvrError(f"edge {ei}: length_mm {e[5]} != {c[-1] * 1000:.0f}")
            bb = (min(v[0] for v in vs), min(v[1] for v in vs), max(v[0] for v in vs), max(v[1] for v in vs))
            if tuple(e[10:14]) != bb:
                raise TvrError(f"edge {ei}: bbox mismatch")
        # map each level's vertices to level-0 indices (nesting check)
        maps = [[list(range(len(v))) for v in levels[0]]]
        for li in range(1, len(levels)):
            m_l = []
            for ei in range(len(self.edges)):
                parent = levels[li - 1][ei]
                pmap = maps[li - 1][ei]
                j, out = 0, []
                for v in levels[li][ei]:
                    while j < len(parent) and parent[j] != v:
                        j += 1
                    if j == len(parent):
                        raise TvrError(f"level {li} edge {ei}: vertices not nested in level {li - 1}")
                    out.append(pmap[j])
                    j += 1
                m_l.append(out)
            maps.append(m_l)
        for li, lv in enumerate(self.levels):
            for ci in range(lv[1], lv[1] + lv[2]):
                c = self.chunks[ci]
                i0 = maps[li][c[2]][c[3]]
                if abs(rnd(cum0[c[2]][i0] * 1000) - c[9]) > 1:
                    raise TvrError(f"chunk {ci}: start_mm {c[9]} != {cum0[c[2]][i0] * 1000:.0f}")
        # routes
        n = len(self.routes)
        for ri, r in enumerate(self.routes):
            first, cnt = r[4], r[5]
            if self.version[1] >= 2 and r[2] & ~0xF:
                raise TvrError(f"route {ri}: unknown flag bits")
            if self.version[1] < 2 and (r[2] or r[6]):
                raise TvrError(f"route {ri}: flags and reserved must be 0 in version 0.1")
            group = self.role(r) == ROLE_GROUP
            if first + cnt > len(self.entries):
                raise TvrError(f"route {ri}: bad entry range")
            if group:
                if cnt or r[7] or r[8] or r[9]:
                    raise TvrError(f"route {ri}: a group has no entries, length, ascent or descent")
            elif cnt < 1:
                raise TvrError(f"route {ri}: no entries")
            prev_end, total = None, 0
            for k, (ei, rev, gap) in enumerate(self.route_entries(r)):
                if ei >= len(self.edges):
                    raise TvrError(f"route {ri}: edge index out of range")
                if gap and k == 0:
                    raise TvrError(f"route {ri}: first entry has a gap")
                e = self.edges[ei]
                s, t = (e[2], e[1]) if rev else (e[1], e[2])
                if prev_end is not None and not gap and s != prev_end:
                    raise TvrError(f"route {ri}: entries do not connect")
                prev_end = t
                total += e[5]
            if total != r[7]:
                raise TvrError(f"route {ri}: length_mm {r[7]} != {total}")
            for field, what in ((3, "alternate_of"), (6, "part_of")):
                seen, k = {ri}, ri
                while self.routes[k][field]:
                    k = self.routes[k][field] - 1
                    if k >= n or k in seen:
                        raise TvrError(f"route {ri}: {what} cycle or out of range")
                    seen.add(k)
            if r[3] and self.role(self.routes[r[3] - 1]) == ROLE_GROUP:
                self.warnings.append(f"route {ri}: alternate of a group")
            self.s(r[1])
        return levels, maps, cum0


def info(args):
    t = Tvr(args.file)
    levels, maps, cum0 = t.validate()
    size = len(t.buf)
    print(f"{args.file}: {size:,} bytes, version {t.version[0]}.{t.version[1]}, "
          f"grid 1e-{t.p} deg, elevation {f'{10 ** -t.q:g} m' if t.has_z else 'none'}: VALID")
    ftags = {t.s(k): t.s(v) for kind, idx, k, v in t.tags if kind == KIND_FILE}
    for k, v in ftags.items():
        print(f"  tag {k}: {v}")
    print("sections:")
    for typ, (data, count, flags) in t.sections.items():
        print(f"  {typ.decode()}  {len(data):8,} bytes  {count:6} records  {'critical' if flags & 1 else ''}")
    print(f"network: {len(t.nodes)} nodes, {len(t.edges)} edges, {len(t.routes)} routes")
    for ri, r in enumerate(t.routes):
        role = ROLE_NAMES.get(t.role(r), "")
        extra = f" {role}" if role else ""
        extra += f", alternate of route {r[3] - 1}" if r[3] else ""
        extra += f", part of route {t.part_of(r)}" if t.part_of(r) is not None else ""
        if t.role(r) == ROLE_GROUP:
            print(f"  route {ri} {t.s(r[1])!r}:{extra}")
            continue
        gaps = sum(1 for e in t.route_entries(r) if e[2])
        extra += f", {gaps} gap{'s' if gaps != 1 else ''}" if gaps else ""
        print(f"  route {ri} {t.s(r[1])!r}: {r[5]} edges, {r[7] / 1e6:.2f} km, "
              f"+{r[8] / 10:.0f} m / -{r[9] / 10:.0f} m{extra}")
    print("levels:")
    for li, lv in enumerate(t.levels):
        nv = sum(len(v) for v in levels[li])
        nb = sum(t.chunks[ci][1] for ci in range(lv[1], lv[1] + lv[2]))
        print(f"  level {li}: tolerance {lv[0] / 1000:g} m, {lv[2]} chunks, {nv} vertices, "
              f"{nb:,} payload bytes ({nb / max(1, nv - len(t.edges)):.2f} B/vector)")
    if t.map_sections:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import tvrmap
        m = tvrmap.MapReader(t)
        stats = m.validate()
        print("map sources:")
        for i, src in enumerate(m.sources):
            print(f"  {i}: {t.s(src[0])} ({t.s(src[1])}, {t.s(src[3])}) {t.s(src[2])}")
        print("map layers:")
        for st in stats:
            if st.get("skipped"):
                print(f"  layer {st['layer']}: unknown kind {st['kind']}, skipped")
                continue
            print(f"  layer {st['layer']} {st['name']!r} ({tvrmap.KIND_NAMES[st['kind']]}): {st['tiles']} tiles, "
                  f"{st['bytes']:,} bytes ({st['raw']:,} uncompressed), per level {st['levels']}")
    for w in sorted(set(t.warnings)):
        print(f"warning: {w}")
    if args.compare:
        compare(t, levels[0], args.compare)


def compare(t, level0, gpx_path):
    """Max deviation of the source GPX points from the level-0 geometry."""
    _, lines, _ = read_gpx(gpx_path)
    lat0 = sum(v[1] for vs in level0 for v in vs) / sum(len(vs) for vs in level0) / t.cs
    kx = math.cos(math.radians(lat0)) * 111319.49
    ky = 111132.95

    def xy(lon, lat):
        return (lon * kx, lat * ky)

    segs = []
    for vs in level0:
        for a, b in zip(vs, vs[1:]):
            segs.append((xy(a[0] / t.cs, a[1] / t.cs), xy(b[0] / t.cs, b[1] / t.cs), a[2] / t.zs, b[2] / t.zs))
    hmax = vmax = 0.0
    hs = []
    for _, pts in lines:
        for lon, lat, ele in pts:
            p = xy(lon, lat)
            best = (math.inf, 0.0)
            for a, b, za, zb in segs:
                if abs(p[0] - a[0]) > 3000 and abs(p[0] - b[0]) > 3000:
                    continue
                d, tt = point_segment_3d((p[0], p[1], 0), (a[0], a[1], 0), (b[0], b[1], 0))
                if d < best[0]:
                    best = (d, za + tt * (zb - za))
            hs.append(best[0])
            hmax = max(hmax, best[0])
            if ele is not None and t.has_z:
                vmax = max(vmax, abs(ele - best[1]))
    hs.sort()
    print(f"compare with {gpx_path}: {len(hs)} source points, horizontal max {hmax:.2f} m, "
          f"p95 {hs[int(len(hs) * 0.95)]:.2f} m, vertical max {vmax:.2f} m")


def togpx(args):
    t = Tvr(args.file)
    levels, _, _ = t.validate()
    verts = levels[args.level]
    ftags = {t.s(k): t.s(v) for kind, idx, k, v in t.tags if kind == KIND_FILE}

    def fmt(v):
        s = f'<trkpt lat="{v[1] / t.cs:.{t.p}f}" lon="{v[0] / t.cs:.{t.p}f}">'
        if t.has_z:
            s += f"<ele>{v[2] / t.zs:.{t.q}f}</ele>"
        return s + "</trkpt>"

    out = ['<?xml version="1.0" encoding="UTF-8"?>',
           '<gpx version="1.1" creator="Universal Trail Vector prototype" '
           'xmlns="http://www.topografix.com/GPX/1/1">', "  <metadata>"]
    if ftags.get("name"):
        out.append(f"    <name>{escape(ftags['name'])}</name>")
    if ftags.get("description"):
        out.append(f"    <desc>{escape(ftags['description'])}</desc>")
    if ftags.get("attribution"):
        lic = f"<license>{escape(ftags['license'])}</license>" if ftags.get("license") else ""
        out.append(f"    <copyright author={quoteattr(ftags['attribution'])}>{lic}</copyright>")
    out.append("  </metadata>")
    used = set()
    for r in t.routes:
        if t.role(r) == ROLE_GROUP:
            continue
        out.append(f"  <trk><name>{escape(t.s(r[1]))}</name><trkseg>")
        first = True
        for ei, rev, gap in t.route_entries(r):
            used.add(ei)
            if gap:  # a gap starts a new track segment (SPEC 4.5)
                out.append("  </trkseg><trkseg>")
                first = True
            vs = verts[ei][::-1] if rev else verts[ei]
            for p in (vs if first else vs[1:]):
                out.append("    " + fmt(p))
            first = False
        out.append("  </trkseg></trk>")
    for ei, vs in enumerate(verts):
        if ei not in used:
            out.append(f"  <trk><name>{escape(t.s(t.edges[ei][3]))}</name><trkseg>")
            out += ["    " + fmt(p) for p in vs]
            out.append("  </trkseg></trk>")
    out.append("</gpx>")
    with open(args.output, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
    print(f"wrote {args.output}")


def add_map(args):
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import tvrmap
    with open(args.file, "rb") as f:
        buf = f.read()
    Tvr(args.file).validate()
    out = tvrmap.attach(buf, tvrmap.load_manifest(args.manifest))
    with open(args.output, "wb") as f:
        f.write(out)
    print(f"wrote {args.output}: {len(out)} bytes")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("convert", help="GPX to .tvr")
    c.add_argument("input")
    c.add_argument("output")
    c.add_argument("--precision", type=int, default=5)
    c.add_argument("--elevation-precision", type=int, default=0)
    c.add_argument("--simplify", type=float, default=1.0, help="level-0 tolerance in meters, 0 = keep all")
    c.add_argument("--levels", default="160,640,2560", help="LOD tolerances in meters")
    c.add_argument("--chunk", type=int, default=1024, help="max vertices per chunk")
    c.set_defaults(func=convert)
    i = sub.add_parser("info", help="validate and describe a .tvr file")
    i.add_argument("file")
    i.add_argument("--compare", help="source GPX to measure deviation against")
    i.set_defaults(func=info)
    g = sub.add_parser("togpx", help=".tvr to GPX")
    g.add_argument("file")
    g.add_argument("output")
    g.add_argument("--level", type=int, default=0)
    g.set_defaults(func=togpx)
    mp = sub.add_parser("map", help="add map layers to a .tvr file")
    mp.add_argument("file")
    mp.add_argument("manifest", help="JSON file naming the sources and layers")
    mp.add_argument("output")
    mp.set_defaults(func=add_map)
    args = ap.parse_args(argv)
    try:
        args.func(args)
    except TvrError as e:
        print(f"INVALID: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
