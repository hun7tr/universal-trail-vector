"""Tests for osm2tvr.py on a small hand-made OSM extract (no network, no elevation)."""
import gzip
import json
import os
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "..", "prototype"))
import osm2tvr  # noqa: E402
import tvr  # noqa: E402

# Nodes on a line going north at lon -110.0; ~111 m apart.
NODES = {i: (-110.0, 43.0 + 0.001 * i) for i in range(1, 8)}
NODES.update({
    20: (-109.998, 43.003), 21: (-109.998, 43.005),         # alternate X: from node 2 to node 6
    30: (-110.0, 43.008), 31: (-110.0, 43.009),             # alternate Y, first piece from node 7
    32: (-110.0, 43.00927), 33: (-110.0, 43.0105),          # second piece starts 30 m further
    40: (-110.003, 43.001),                                 # dead-end spur way inside section A
})


def extract():
    ways = {
        101: [1, 2, 3], 102: [3, 4, 5],         # section A
        103: [5, 6, 7],                          # section B
        104: [2, 20, 21, 6],                     # alternate X joins the main route mid-way (nodes 2 and 6)
        105: [7, 30, 31], 106: [32, 33],         # alternate Y with a 30 m gap
    }
    rels = [
        dict(type="relation", id=1, tags=dict(type="superroute", name="Test Trail"),
             members=[dict(type="relation", ref=2, role=""), dict(type="relation", ref=3, role="")]),
        # members deliberately out of order and one way reversed
        dict(type="relation", id=2, tags=dict(type="route", name="Section A"),
             members=[dict(type="way", ref=102, role=""), dict(type="way", ref=101, role="")]),
        dict(type="relation", id=3, tags=dict(type="route", name="Section B"),
             members=[dict(type="way", ref=103, role="")]),
        dict(type="relation", id=10, tags=dict(type="route", name="Test Alternates"),
             members=[dict(type="relation", ref=11, role=""), dict(type="relation", ref=12, role=""),
                      dict(type="relation", ref=13, role="")]),
        dict(type="relation", id=11, tags=dict(type="route", name="X Alternate"),
             members=[dict(type="way", ref=104, role="")]),
        dict(type="relation", id=12, tags=dict(type="route", name="Y Route"),
             members=[dict(type="way", ref=105, role=""), dict(type="way", ref=106, role="")]),
        dict(type="relation", id=13, tags=dict(type="route", name="Z Old Route"),
             members=[dict(type="way", ref=105, role="")]),
    ]
    els = rels + [dict(type="way", id=k, tags=dict(highway="path", name="W%d" % k), nodes=v) for k, v in ways.items()]
    els += [dict(type="node", id=k, lon=v[0], lat=v[1]) for k, v in NODES.items()]
    return dict(elements=els)


class OsmToTvr(unittest.TestCase):
    def convert(self, *extra):
        d = tempfile.mkdtemp()
        src = os.path.join(d, "in.json.gz")
        with gzip.open(src, "wt") as f:
            json.dump(extract(), f)
        out = os.path.join(d, "out.tvr")
        rep = os.path.join(d, "report.json")
        osm2tvr.main([src, out, "--main", "1", "--alternates", "10", "--report", rep, "--levels", "40", *extra])
        t = tvr.Tvr(out)
        t.validate()
        return t, json.load(open(rep))

    def route(self, t, name):
        for r in t.routes:
            if t.s(r[1]) == name:
                return r
        self.fail("no route %r in %s" % (name, [t.s(r[1]) for r in t.routes]))

    def test_main_route_is_one_continuous_route_south_to_north(self):
        t, rep = self.convert()
        main = t.routes[0]
        self.assertEqual(t.s(main[1]), "Test Trail")
        first = t.rtel[main[4]]
        start = t.edges[first >> 1][2 if first & 1 else 1]
        self.assertAlmostEqual(t.nodes[start][2] / t.cs, 43.001, places=5)  # southern end
        self.assertAlmostEqual(main[7] / 1000, 666.9, delta=2.0)  # 6 x ~111 m

    def test_junction_in_the_middle_of_a_way(self):
        t, rep = self.convert()
        deg = {}
        for e in t.edges:
            for n in (e[1], e[2]):
                deg[n] = deg.get(n, 0) + 1
        lats = sorted(round(t.nodes[n][2] / t.cs, 3) for n, d in deg.items() if d >= 3)
        self.assertEqual(lats, [43.002, 43.006])
        x = self.route(t, "X Alternate")
        self.assertEqual(x[3], 1)  # alternate of route 0
        self.assertEqual(rep["alternates_attach"].get("both ends on main route"), 1)

    def test_gap_splits_route_into_parts(self):
        t, rep = self.convert()
        self.route(t, "Y Route (part 1 of 2)")
        self.route(t, "Y Route (part 2 of 2)")
        self.assertEqual(len(rep["gaps"]), 1)
        self.assertAlmostEqual(rep["gaps"][0]["m"], 30, delta=1)

    def test_small_gap_bridged_and_tagged(self):
        t, rep = self.convert("--max-gap", "50")
        self.route(t, "Y Route")
        gap_edges = [idx for kind, idx, k, v in t.tags if kind == 2 and t.s(k) == "gap" and t.s(v) == "yes"]
        self.assertEqual(len(gap_edges), 1)
        self.assertAlmostEqual(t.edges[gap_edges[0]][5] / 1000, 30, delta=1)

    def test_old_routes_excluded_and_attribution_written(self):
        t, rep = self.convert()
        names = [t.s(r[1]) for r in t.routes]
        self.assertFalse(any("Old" in n for n in names))
        ftags = {t.s(k): t.s(v) for kind, idx, k, v in t.tags if kind == 0}
        self.assertIn("OpenStreetMap", ftags["attribution"])
        self.assertIn("ODbL", ftags["license"])

    def test_shared_ways_become_one_edge_chain(self):
        t, rep = self.convert()
        # ways 101+102+103 form the main line; it is split only at the two junctions
        main = t.routes[0]
        self.assertEqual(main[5], 3)


if __name__ == "__main__":
    unittest.main()
