#!/usr/bin/env python3
"""Convert an OpenStreetMap hiking route (with alternates) into a .tvr trail network.

Input is OSM data in Overpass JSON form: one object with an "elements" list of
relations (tags, members), ways (tags, nodes) and nodes (lat, lon, optional "ele").
Get it with an Overpass query such as (CDT: main superroute and alternates):

    [out:json][timeout:600];
    relation(id:921198,8065438);
    (._; >>;);
    out body;

Usage:
    python3 tools/osm/osm2tvr.py cdt.osm.json cdt.tvr \
        --main 921198 --alternates 8065438 --dem ~/.cache/tvr-dem --report cdt-report.json

How the network is built (see tools/osm/README.md):
- Every relation below --main is one section of the main route, in member order. Every
  relation below --alternates that has ways (directly or in sub-relations) is one
  alternate. Relations whose name matches --exclude are skipped (default: old routes).
- Ways of a route are chained end to end by geometry (member order breaks ties). Where
  the chain breaks, the route gets a gap; SPEC 0.1 cannot store gaps, so each gap-free
  piece becomes its own route ("part 2 of 5").
- The network is the union of all used ways. A network node is placed wherever the trail
  branches, ends, or the set of routes using it changes; everything between two network
  nodes becomes one edge, however many OSM ways it is made of.
"""
import argparse
import collections
import json
import math
import os
import re
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "prototype"))
import tvr  # noqa: E402  (the Python prototype writer)

ODBL_ATTRIBUTION = "© OpenStreetMap contributors"
ODBL_LICENSE = "ODbL-1.0 (https://opendatacommons.org/licenses/odbl/1-0/)"


# ---------------------------------------------------------------------------
# Loading

def load(path):
    opener = open
    if path.endswith(".gz"):
        import gzip
        opener = gzip.open
    with opener(path, "rt", encoding="utf-8") as f:
        data = json.load(f)
    rels, ways, nodes = {}, {}, {}
    for e in data["elements"]:
        t = e["type"]
        if t == "relation":
            rels[e["id"]] = (e.get("tags", {}), [(m["type"], m["ref"], m.get("role", "")) for m in e.get("members", [])])
        elif t == "way":
            ways[e["id"]] = (e.get("tags", {}), e["nodes"])
        elif t == "node":
            nodes[e["id"]] = (e["lon"], e["lat"], e.get("ele"))
    return data.get("osm3s", {}), rels, ways, nodes


def descendant_ways(rels, rid, seen=None):
    """Way ids below a relation, depth first in member order."""
    seen = seen if seen is not None else set()
    if rid in seen or rid not in rels:
        return []
    seen.add(rid)
    out = []
    for typ, ref, role in rels[rid][1]:
        if typ == "way":
            out.append(ref)
        elif typ == "relation":
            out += descendant_ways(rels, ref, seen)
    return out


def route_units(rels, main_id, alt_id, exclude):
    """Returns [(kind, name, relation id, tags, [way ids])]. kind is 'main-section' or 'alternate'."""
    units = []
    if main_id:
        for typ, ref, role in rels[main_id][1]:
            if typ == "relation" and ref in rels:
                t = rels[ref][0]
                units.append(("main-section", t.get("name", "section %d" % ref), ref, t,
                              descendant_ways(rels, ref)))

    def walk(rid, depth):
        tags, mem = rels[rid]
        name = tags.get("name", "relation %d" % rid)
        if exclude and exclude.search(name):
            return
        direct = [ref for typ, ref, role in mem if typ == "way"]
        subrels = [ref for typ, ref, role in mem if typ == "relation" and ref in rels]
        # a relation is an alternate if it has ways and is not just a collection of alternates
        # whose sub-relations all have their own ways (then the sub-relations are the alternates)
        sub_have_ways = [bool(descendant_ways(rels, s)) for s in subrels]
        is_collection = depth == 0 or (subrels and name.lower().endswith(("alternates", "alternate routes")))
        if not is_collection:
            ways = [w for w in descendant_ways(rels, rid)]
            ways = [w for w in ways if not excluded_way(rels, rid, w, exclude)]
            if ways:
                units.append(("alternate", name, rid, tags, ways))
            return
        if direct:
            units.append(("alternate", name + " (connector)", rid, tags, direct))
        for s, has in zip(subrels, sub_have_ways):
            if has:
                walk(s, depth + 1)

    if alt_id:
        walk(alt_id, 0)
    return units


def excluded_way(rels, rid, way, exclude):
    """True if the way only comes from an excluded sub-relation of rid."""
    if not exclude:
        return False
    for typ, ref, role in rels[rid][1]:
        if typ == "way" and ref == way:
            return False
    for typ, ref, role in rels[rid][1]:
        if typ == "relation" and ref in rels:
            name = rels[ref][0].get("name", "")
            if way in descendant_ways(rels, ref) and not exclude.search(name):
                return False
    return True


# ---------------------------------------------------------------------------
# Chaining ways into gap-free parts

def chain(way_ids, ways):
    """Chain ways end to end. Returns a list of parts; a part is a list of (way id, forward)."""
    order = {}
    for i, w in enumerate(way_ids):
        order.setdefault(w, i)
    ids = [w for w in order if w in ways and len(ways[w][1]) >= 2]
    at = collections.defaultdict(list)  # endpoint node -> way ids
    for w in ids:
        nds = ways[w][1]
        at[nds[0]].append(w)
        at[nds[-1]].append(w)
    used = set()

    def extend(end_node):
        out = []
        while True:
            cand = [w for w in at[end_node] if w not in used]
            if not cand:
                return out
            w = min(cand, key=order.get)
            used.add(w)
            nds = ways[w][1]
            fwd = nds[0] == end_node
            out.append((w, fwd))
            end_node = nds[-1] if fwd else nds[0]

    parts = []
    for w in ids:  # member order
        if w in used:
            continue
        used.add(w)
        nds = ways[w][1]
        ahead = extend(nds[-1])
        behind = extend(nds[0])
        part = [(x, not f) for x, f in reversed(behind)] + [(w, True)] + ahead
        parts.append(part)
    return parts


def part_nodes(part, ways):
    seq = []
    for w, fwd in part:
        nds = ways[w][1] if fwd else ways[w][1][::-1]
        seq += nds if not seq else nds[1:]
    return seq


def reverse_part(part):
    return [(w, not f) for w, f in reversed(part)]


def order_parts(parts, ways, nodes, south_to_north=False):
    """Order and orient the gap-free parts of one route so that each part starts near
    where the previous one ended (greedy nearest neighbour from the southern end)."""
    if not parts:
        return parts
    ends = lambda p: (part_nodes(p, ways)[0], part_nodes(p, ways)[-1])

    def lat(n):
        return nodes[n][1]

    def dist(a, b):
        return tvr.segment_distance(nodes[a][0], nodes[a][1], nodes[b][0], nodes[b][1])

    remaining = list(parts)
    if south_to_north or len(parts) > 1:
        # start with the part that has the southernmost end, oriented away from it
        first = min(remaining, key=lambda p: min(lat(e) for e in ends(p)))
        remaining.remove(first)
        a, b = ends(first)
        if lat(b) < lat(a):
            first = reverse_part(first)
        out = [first]
    else:
        out = [remaining.pop(0)]
    while remaining:
        cur = part_nodes(out[-1], ways)[-1]
        best, best_d, best_rev = None, None, False
        for p in remaining:
            a, b = ends(p)
            for d, rev in ((dist(cur, a), False), (dist(cur, b), True)):
                if best_d is None or d < best_d:
                    best, best_d, best_rev = p, d, rev
        remaining.remove(best)
        out.append(reverse_part(best) if best_rev else best)
    return out


# ---------------------------------------------------------------------------
# Network

def build_network(routes, ways, force_split=()):
    """routes: [dict(name, parts=[node sequence], ...)] where every node sequence is one
    gap-free route. Returns (edges, route_entries): edges are node sequences between
    network nodes; route_entries[k] is the list of (edge index, reversed) of route k."""
    seg_routes = collections.defaultdict(set)   # undirected segment -> route ids
    nbrs = collections.defaultdict(set)
    endpoints = set()
    for k, r in enumerate(routes):
        seq = r["nodes"]
        endpoints.add(seq[0])
        endpoints.add(seq[-1])
        for a, b in zip(seq, seq[1:]):
            if a == b:
                continue
            seg_routes[frozenset((a, b))].add(k)
            nbrs[a].add(b)
            nbrs[b].add(a)

    def is_split(n):
        if n in endpoints or len(nbrs[n]) != 2:
            return True
        a, b = nbrs[n]
        return seg_routes[frozenset((n, a))] != seg_routes[frozenset((n, b))]

    split = {n for n in nbrs if is_split(n)} | (set(force_split) & set(nbrs))
    edges, edge_of = [], {}  # (a, b) directed first segment -> (edge index, reversed)
    visited = set()

    def walk(start, nxt):
        seq = [start, nxt]
        while seq[-1] not in split:
            a, b = nbrs[seq[-1]]
            n = b if a == seq[-2] else a
            seq.append(n)
            if seq[-1] == start:
                break
        return seq

    for s in sorted(split):
        for n in sorted(nbrs[s]):
            if frozenset((s, n)) in visited:
                continue
            seq = walk(s, n)
            for a, b in zip(seq, seq[1:]):
                visited.add(frozenset((a, b)))
            ei = len(edges)
            edges.append(seq)
            edge_of[(seq[0], seq[1])] = (ei, False)
            edge_of[(seq[-1], seq[-2])] = (ei, True)
    # loops without any split node
    for seg in list(seg_routes):
        if seg in visited:
            continue
        a, b = sorted(seg)
        split.add(a)
        seq = walk(a, b)
        for x, y in zip(seq, seq[1:]):
            visited.add(frozenset((x, y)))
        ei = len(edges)
        edges.append(seq)
        edge_of[(seq[0], seq[1])] = (ei, False)
        edge_of[(seq[-1], seq[-2])] = (ei, True)

    entries = []
    for r in routes:
        seq = [n for i, n in enumerate(r["nodes"]) if i == 0 or n != r["nodes"][i - 1]]
        out, i = [], 0
        while i < len(seq) - 1:
            ei, rev = edge_of[(seq[i], seq[i + 1])]
            e = edges[ei][::-1] if rev else edges[ei]
            assert seq[i:i + len(e)] == e, "route leaves an edge in the middle"
            out.append((ei, rev))
            i += len(e) - 1
        entries.append(out)
    return edges, entries


# ---------------------------------------------------------------------------
# Main

def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("input", help="Overpass JSON (.json or .json.gz)")
    ap.add_argument("output", help=".tvr file to write")
    ap.add_argument("--main", type=int, help="relation id of the main route (superroute with sections)")
    ap.add_argument("--alternates", type=int, help="relation id of the collection of alternates")
    ap.add_argument("--exclude", default=r"\bold route\b(?!.*now alternate)|\bXX\b|\bxx\b|misc",
                    help="skip relations whose name matches this regex (case-insensitive); '' keeps all. "
                         "The default skips the CDT's historical routes")
    ap.add_argument("--name", help="file name tag (default: name of --main)")
    ap.add_argument("--dem", help="directory with/for .hgt.gz elevation tiles; without it, no elevation")
    ap.add_argument("--precision", type=int, default=5)
    ap.add_argument("--simplify", type=float, default=1.0, help="level-0 tolerance in meters")
    ap.add_argument("--levels", default="10,40,160,640,2560",
                    help="tolerances of the overview levels in meters, comma separated ('' for none)")
    ap.add_argument("--max-gap", type=float, default=0.0,
                    help="join route parts whose ends are at most this many meters apart (default 0: never)")
    ap.add_argument("--source", default="", help="text for the 'source' file tag")
    ap.add_argument("--report", help="write statistics as JSON")
    ap.add_argument("--dump-source", help="write the unsimplified source geometry (edges and routes as "
                    "[lon, lat, ele] lists, in file order) as JSON, for measure.py")
    args = ap.parse_args(argv)
    t0 = time.time()

    meta, rels, ways, nodes = load(args.input)
    exclude = re.compile(args.exclude, re.I) if args.exclude else None
    units = route_units(rels, args.main, args.alternates, exclude)
    missing_ways = sorted({w for u in units for w in u[4] if w not in ways})
    missing_nodes = sorted({n for u in units for w in u[4] if w in ways for n in ways[w][1] if n not in nodes})
    if missing_nodes:
        bad = {n for n in missing_nodes}
        for w in list(ways):
            if any(n in bad for n in ways[w][1]):
                del ways[w]

    # elevation
    has_ele = False
    if args.dem:
        sys.path.insert(0, HERE)
        import dem as demmod
        d = demmod.Dem(args.dem)
        used_nodes = {n for u in units for w in u[4] if w in ways for n in ways[w][1]}
        for n in used_nodes:
            lon, lat, ele = nodes[n]
            if ele is None:
                ele = d.elevation(lon, lat)
            nodes[n] = (lon, lat, ele)
        has_ele = True

    # routes: main sections are concatenated into one main route, then split at gaps
    report = dict(input=os.path.basename(args.input), units=[], gaps=[], bridged=[],
                  missing_ways=missing_ways, missing_nodes=len(missing_nodes))
    routes = []
    all_bridges = set()

    def dist(a, b):
        return tvr.segment_distance(nodes[a][0], nodes[a][1], nodes[b][0], nodes[b][1])

    def add_route(kind, name, rid, tags, parts):
        seqs = [part_nodes(p, ways) for p in parts]
        # optional: join parts across tiny gaps (the ends are then joined by a straight line)
        merged = [seqs[0]] if seqs else []
        bridges = []
        for s in seqs[1:]:
            if merged[-1][-1] == s[0]:  # parts that meet at a shared node are one route
                merged[-1] = merged[-1] + s[1:]
                continue
            g = dist(merged[-1][-1], s[0])
            if g <= args.max_gap:
                bridges.append(frozenset((merged[-1][-1], s[0])))
                report["bridged"].append(dict(route=name, m=round(g, 1)))
                merged[-1] = merged[-1] + s
            else:
                merged.append(s)
        all_bridges.update(bridges)
        first = len(routes)
        for i, s in enumerate(merged):
            label = name if len(merged) == 1 else "%s (part %d of %d)" % (name, i + 1, len(merged))
            routes.append(dict(kind=kind, name=label, base=name, rel=rid, tags=tags, nodes=s, part=i,
                               parts=len(merged), first=first))
        for a, b in zip(merged, merged[1:]):
            report["gaps"].append(dict(route=name, m=round(dist(a[-1], b[0]), 1),
                                       at=[round(nodes[a[-1]][0], 5), round(nodes[a[-1]][1], 5)]))
        return merged

    main_units = [u for u in units if u[0] == "main-section"]
    alt_units = [u for u in units if u[0] == "alternate"]
    if main_units:
        parts = []
        for kind, name, rid, tags, wl in main_units:
            ps = chain(wl, ways)
            report["units"].append(dict(kind=kind, name=name, rel=rid, ways=len(wl), parts=len(ps)))
            parts += ps
        parts = order_parts(parts, ways, nodes, south_to_north=True)
        mtags = rels[args.main][0]
        add_route("main", mtags.get("name", "main route"), args.main, mtags, parts)
    for kind, name, rid, tags, wl in alt_units:
        ps = order_parts(chain(wl, ways), ways, nodes)
        report["units"].append(dict(kind=kind, name=name, rel=rid, ways=len(wl), parts=len(ps)))
        add_route(kind, name, rid, tags, ps)

    edges, entries = build_network(routes, ways, force_split={n for b in all_bridges for n in b})

    # which OSM ways make up each edge (for names and tags)
    seg_way = {}
    for w, (wt, nds) in ways.items():
        for a, b in zip(nds, nds[1:]):
            seg_way.setdefault(frozenset((a, b)), w)

    net = tvr.Network(precision=args.precision, elevation_precision=0, has_elevation=has_ele)
    edge_index, dropped = {}, []
    for ei, seq in enumerate(edges):
        wl = []
        for a, b in zip(seq, seq[1:]):
            w = seg_way.get(frozenset((a, b)))
            if w is not None and (not wl or wl[-1] != w):
                wl.append(w)
        names = {ways[w][0].get("name", "") for w in wl}
        hw = {ways[w][0].get("highway", "") for w in wl}
        pts = [(nodes[n][0], nodes[n][1], nodes[n][2] if has_ele else None) for n in seq]
        idx = net.add_line(pts, name=names.pop() if len(names) == 1 else "", simplify_m=args.simplify)
        if idx is None:
            dropped.append(ei)
            continue
        edge_index[ei] = idx
        if len(seq) == 2 and frozenset(seq) in all_bridges:
            net.edges[idx]["tags"]["gap"] = "yes"  # straight line across a gap in the OSM route
            net.edges[idx]["name"] = ""
        elif len(hw) == 1 and "" not in hw:
            net.edges[idx]["tags"]["highway"] = hw.pop()
    # tiny edges (shorter than one grid step) vanish; their two nodes were merged by quantization
    route_index = {}
    for k, r in enumerate(routes):
        ents = [(edge_index[e], rev) for e, rev in entries[k] if e in edge_index]
        if not ents:
            continue
        rtags = {"osm:relation": str(r["rel"]), "kind": r["kind"]}
        for key in ("ref", "ref:cdtc", "ref:ley", "wikidata"):
            if key in r["tags"]:
                rtags[key] = r["tags"][key]
        if r["parts"] > 1:
            rtags["part"] = "%d/%d" % (r["part"] + 1, r["parts"])
        route_index[k] = net.add_route(r["name"], ents, tags=rtags)
    # alternates point to the main route part they branch off from (or the closest one)
    main_parts = [k for k, r in enumerate(routes) if r["kind"] == "main" and k in route_index]
    main_nodes = {k: set(routes[k]["nodes"]) for k in main_parts}
    attach = collections.Counter()
    for k, r in enumerate(routes):
        if r["kind"] != "alternate" or k not in route_index or not main_parts:
            continue
        s, e = r["nodes"][0], r["nodes"][-1]
        on = [m for m in main_parts if s in main_nodes[m] or e in main_nodes[m]]
        both = [m for m in on if s in main_nodes[m] and e in main_nodes[m]]
        sib = [j for j in range(r["first"], r["first"] + r["parts"]) if j != k and j in route_index
               and (s in routes[j]["nodes"] or e in routes[j]["nodes"])]
        if both:
            parent = both[0]
            attach["both ends on main route"] += 1
        elif on:
            parent = on[0]
            attach["one end on main route"] += 1
        elif sib:
            parent = sib[0]
            attach["branches off another part of the same alternate"] += 1
        else:
            parent = min(main_parts, key=lambda m: min(dist(s, n) for n in routes[m]["nodes"][::20]))
            attach["not connected (nearest main route part)"] += 1
        net.routes[route_index[k]]["alternate_of"] = route_index[parent]

    name = args.name or (rels[args.main][0].get("name") if args.main else "OSM routes")
    net.tags["name"] = name
    net.tags["attribution"] = ODBL_ATTRIBUTION + ("; " + demmod.ATTRIBUTION if has_ele else "")
    net.tags["license"] = ODBL_LICENSE
    net.tags["source"] = args.source or ("OpenStreetMap relations %s" % ", ".join(
        str(x) for x in (args.main, args.alternates) if x))
    net.tags["generator"] = "tools/osm/osm2tvr.py"
    levels_m = tuple(float(x) for x in args.levels.split(",") if x.strip())
    size = net.write(args.output, levels_m=levels_m, simplify_m=args.simplify)
    if args.dump_source:
        def coords(seq):
            return [[nodes[n][0], nodes[n][1], round(nodes[n][2], 1) if has_ele and nodes[n][2] is not None else None]
                    for n in seq]
        with open(args.dump_source, "w") as f:
            json.dump(dict(edges=[coords(edges[ei]) for ei in sorted(edge_index, key=edge_index.get)],
                           routes=[dict(name=routes[k]["name"], coords=coords(routes[k]["nodes"]))
                                   for k in sorted(route_index, key=route_index.get)]), f)
    t1 = time.time()

    report.update(
        file_bytes=size, seconds=round(t1 - t0, 1), osm_ways=len({w for u in units for w in u[4]}),
        osm_nodes=len({n for u in units for w in u[4] if w in ways for n in ways[w][1]}),
        routes=len(net.routes), network_nodes=len(net.nodes), edges=len(net.edges),
        dropped_tiny_edges=len(dropped), alternates_attach=dict(attach))
    if args.report:
        with open(args.report, "w") as f:
            json.dump(report, f, indent=1, ensure_ascii=False)
    print("%s: %d bytes, %d routes, %d edges, %d nodes, %d gaps, %.1f s" % (
        args.output, size, len(net.routes), len(net.edges), len(net.nodes), len(report["gaps"]), t1 - t0))


if __name__ == "__main__":
    main()
