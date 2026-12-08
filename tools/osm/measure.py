#!/usr/bin/env python3
"""Measure a .tvr file against the source geometry that osm2tvr.py dumped (--dump-source).

    python3 tools/osm/measure.py cdt.tvr cdt-source.json [--gpx-out cdt.gpx]

Prints:
- file size per section and per level (payload and chunk directory),
- the same data as GPX and GeoJSON (plain and gzip) for comparison,
- deviation of every source point from the level-0 geometry (horizontal and vertical),
- network shape: junctions, dead ends, connected pieces, alternates attached to their parent,
- what an app reads to show the whole trail, and timings of the Python reader.
"""
import argparse
import collections
import gzip
import json
import math
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "prototype"))
import tvr  # noqa: E402


def local_xy(lat0):
    kx = math.cos(math.radians(lat0)) * 111319.49
    ky = 111132.95
    return lambda lon, lat: (lon * kx, lat * ky)


def deviation(edge_src, edge_l0, cs, zs):
    """Distance of each source point of one edge from the edge's level-0 polyline.
    Both are ordered along the edge, so a moving window finds the nearest segment."""
    lat0 = edge_src[len(edge_src) // 2][1]
    xy = local_xy(lat0)
    l0 = [(xy(x / cs, y / cs), z / zs) for x, y, z in edge_l0]
    out_h, out_v = [], []
    j = 0
    for lon, lat, ele in edge_src:
        p = xy(lon, lat)
        best = (math.inf, 0.0, j)
        for k in range(max(0, j - 2), min(len(l0) - 1, j + 400)):
            (a, za), (b, zb) = l0[k], l0[k + 1]
            d, t = tvr.point_segment_3d((p[0], p[1], 0), (a[0], a[1], 0), (b[0], b[1], 0))
            if d < best[0]:
                best = (d, za + t * (zb - za), k)
        out_h.append(best[0])
        if ele is not None:
            out_v.append(abs(ele - best[1]))
        j = best[2]
    return out_h, out_v


def pct(vals, q):
    vals = sorted(vals)
    return vals[min(len(vals) - 1, int(len(vals) * q))] if vals else 0.0


def gpx_text(routes, name):
    out = ['<?xml version="1.0" encoding="UTF-8"?>',
           '<gpx version="1.1" creator="tools/osm/measure.py" xmlns="http://www.topografix.com/GPX/1/1">',
           '<metadata><name>%s</name><copyright author="OpenStreetMap contributors"><license>'
           'https://opendatacommons.org/licenses/odbl/1-0/</license></copyright></metadata>' % name]
    for r in routes:
        out.append("<trk><name>%s</name><trkseg>" % r["name"].replace("&", "&amp;"))
        for lon, lat, ele in r["coords"]:
            e = "<ele>%.1f</ele>" % ele if ele is not None else ""
            out.append('<trkpt lat="%.7f" lon="%.7f">%s</trkpt>' % (lat, lon, e))
        out.append("</trkseg></trk>")
    out.append("</gpx>")
    return "\n".join(out).encode()


def geojson_text(routes):
    feats = [dict(type="Feature", properties=dict(name=r["name"]),
                  geometry=dict(type="LineString", coordinates=[[round(lon, 7), round(lat, 7)] + ([ele] if ele is not None else [])
                                                                for lon, lat, ele in r["coords"]]))
             for r in routes]
    return json.dumps(dict(type="FeatureCollection", features=feats), separators=(",", ":")).encode()


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("tvr")
    ap.add_argument("source", help="JSON written by osm2tvr.py --dump-source")
    ap.add_argument("--gpx-out")
    ap.add_argument("--geojson-out")
    ap.add_argument("--json", help="write the numbers as JSON")
    args = ap.parse_args(argv)
    res = {}

    t0 = time.perf_counter()
    t = tvr.Tvr(args.tvr)
    t1 = time.perf_counter()
    levels, _, _ = t.validate()
    t2 = time.perf_counter()
    src = json.load(open(args.source))
    size = len(t.buf)
    res["file_bytes"] = size
    res["sections"] = {typ.decode(): len(data) for typ, (data, count, flags) in t.sections.items()}
    print("%s: %s bytes" % (args.tvr, format(size, ",")))
    for k, v in res["sections"].items():
        print("  %-4s %9s bytes  %5.1f %%" % (k, format(v, ","), 100 * v / size))

    # lengths
    total_km = sum(e[5] for e in t.edges) / 1e6
    res["network_km"] = round(total_km, 1)
    res["main_km"] = round(t.routes[0][7] / 1e6, 1)
    print("network: %d nodes, %d edges, %d routes, %.1f km of edges (main route %.1f km)" % (
        len(t.nodes), len(t.edges), len(t.routes), total_km, res["main_km"]))

    # levels: payload vs directory
    print("levels (payload bytes / directory bytes):")
    res["levels"] = []
    for li, lv in enumerate(t.levels):
        nv = sum(len(v) for v in levels[li])
        nb = sum(t.chunks[ci][1] for ci in range(lv[1], lv[1] + lv[2]))
        dirb = lv[2] * 64
        res["levels"].append(dict(tolerance_m=lv[0] / 1000, chunks=lv[2], vertices=nv, payload=nb, directory=dirb))
        print("  level %d  %6g m  %7d vertices  %8s payload  %7s directory (%2.0f %% of this level)" % (
            li, lv[0] / 1000, nv, format(nb, ","), format(dirb, ","), 100 * dirb / (dirb + nb)))
    tables = size - res["sections"]["GEOM"]
    for li in range(len(t.levels)):
        lv = res["levels"][li]
        if lv["vertices"] < 20000:
            ov = 64 + 32 * len(t.sections) + sum(v for k, v in res["sections"].items() if k not in ("GEOM", "CHNK")) \
                + lv["directory"] + lv["payload"]
            res["overview"] = dict(level=li, bytes=ov, vertices=lv["vertices"])
            print("whole-trail overview at level %d (%g m): %d vertices, %s bytes to read (all small tables, "
                  "that level's chunk records and payloads)" % (li, lv["tolerance_m"], lv["vertices"], format(ov, ",")))
            break

    # accuracy
    hs, vs = [], []
    if len(src["edges"]) != len(t.edges):
        print("warning: source has %d edges, file %d" % (len(src["edges"]), len(t.edges)))
    for ei, e in enumerate(src["edges"][:len(t.edges)]):
        h, v = deviation(e, levels[0][ei], t.cs, t.zs)
        hs += h
        vs += v
    res["deviation"] = dict(points=len(hs), h_max=round(max(hs), 2), h_p95=round(pct(hs, 0.95), 2),
                            h_mean=round(sum(hs) / len(hs), 2),
                            v_max=round(max(vs), 2) if vs else None, v_p95=round(pct(vs, 0.95), 2) if vs else None)
    print("deviation of %d source points from level 0: horizontal max %.2f m, p95 %.2f m, mean %.2f m; "
          "vertical max %s m, p95 %s m" % (len(hs), max(hs), pct(hs, 0.95), sum(hs) / len(hs),
                                           res["deviation"]["v_max"], res["deviation"]["v_p95"]))

    # comparison formats
    gpx = gpx_text(src["routes"], "CDT")
    geo = geojson_text(src["routes"])
    tvr_gz = len(gzip.compress(t.buf, 9))
    res["compare"] = dict(gpx=len(gpx), gpx_gz=len(gzip.compress(gpx, 9)), geojson=len(geo),
                          geojson_gz=len(gzip.compress(geo, 9)), tvr=size, tvr_gz=tvr_gz,
                          source_points=sum(len(r["coords"]) for r in src["routes"]))
    c = res["compare"]
    print("same routes as GPX (all OSM points, 7 decimals, ele 0.1 m): %s bytes, gzip %s" % (
        format(c["gpx"], ","), format(c["gpx_gz"], ",")))
    print("same routes as GeoJSON: %s bytes, gzip %s; .tvr gzip %s" % (
        format(c["geojson"], ","), format(c["geojson_gz"], ","), format(tvr_gz, ",")))
    if args.gpx_out:
        open(args.gpx_out, "wb").write(gpx)
    if args.geojson_out:
        open(args.geojson_out, "wb").write(geo)

    # network shape
    deg = collections.Counter()
    for e in t.edges:
        deg[e[1]] += 1
        deg[e[2]] += 1
    parent = list(range(len(t.nodes)))

    def find(a):
        while parent[a] != a:
            parent[a] = parent[parent[a]]
            a = parent[a]
        return a
    for e in t.edges:
        parent[find(e[1])] = find(e[2])
    pieces = len({find(i) for i in range(len(t.nodes))})
    node_routes = collections.defaultdict(set)
    route_nodes = []
    for ri, r in enumerate(t.routes):
        ns = set()
        for k in range(r[4], r[4] + r[5]):
            v = t.rtel[k] if hasattr(t, "rtel") else None
            ei = v >> 1
            ns.add(t.edges[ei][1])
            ns.add(t.edges[ei][2])
        route_nodes.append(ns)
    alt_ok = alt_one = alt_none = 0
    for ri, r in enumerate(t.routes):
        if not r[3]:
            continue
        p = r[3] - 1
        first = t.rtel[r[4]]
        last = t.rtel[r[4] + r[5] - 1]
        s = t.edges[first >> 1][2 if first & 1 else 1]
        e = t.edges[last >> 1][1 if last & 1 else 2]
        on = (s in route_nodes[p]) + (e in route_nodes[p])
        alt_ok += on == 2
        alt_one += on == 1
        alt_none += on == 0
    res["shape"] = dict(junctions=sum(1 for d in deg.values() if d >= 3), dead_ends=sum(1 for d in deg.values() if d == 1),
                        pieces=pieces, alternates_both_ends_on_parent=alt_ok, alternates_one_end=alt_one,
                        alternates_no_end=alt_none)
    print("shape: %(junctions)d junctions (3+ edges), %(dead_ends)d dead ends, %(pieces)d separate pieces; "
          "alternates on their parent at both ends %(alternates_both_ends_on_parent)d, one end %(alternates_one_end)d, "
          "none %(alternates_no_end)d" % res["shape"])

    # timings (Python, only relative)
    t3 = time.perf_counter()
    for li in range(len(t.levels)):
        t.edge_vertices(li)
    t4 = time.perf_counter()
    res["python_seconds"] = dict(parse=round(t1 - t0, 3), validate=round(t2 - t1, 3), decode_all_levels=round(t4 - t3, 3))
    print("python reader: parse %.3f s, validate %.3f s, decode all levels %.3f s" % (t1 - t0, t2 - t1, t4 - t3))
    if args.json:
        json.dump(res, open(args.json, "w"), indent=1)


if __name__ == "__main__":
    main()
