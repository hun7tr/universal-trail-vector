#!/usr/bin/env python3
"""Tests for map layers in the .tvr prototype. Run: python3 tools/prototype/test_tvrmap.py"""
import importlib.util
import os
import struct
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
_spec = importlib.util.spec_from_file_location("tvr", os.path.join(HERE, "tvr.py"))
tvr = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tvr)
import tvrmap  # noqa: E402

TESTDATA = os.path.join(HERE, "..", "..", "testdata")
TETON_MAP = os.path.join(TESTDATA, "teton-crest-trail-map.tvr")
TETON = os.path.join(TESTDATA, "teton-crest-trail.tvr")
SAMPLE = os.path.join(TESTDATA, "map-sample")


def small_network():
    net = tvr.Network(5, 0, True)
    net.add_line([(-110.80 + i * 0.001, 43.70 + i * 0.0005, 2500.0 + i) for i in range(30)], "Trail")
    net.add_route("Trail", [(0, False)])
    return net


def corridor_raster(width=600, height=300, base=2500):
    """A diagonal band of cells with data, elevation rising to the east."""
    rows = []
    for j in range(height):
        rows.append([base + i // 3 - j // 5 if abs(i - 2 * j) < 80 else None for i in range(width)])
    return rows


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, net):
        p = os.path.join(self.tmp.name, "m.tvr")
        net.write(p, levels_m=(10, 40))
        t = tvr.Tvr(p)
        t.validate()
        return t, tvrmap.MapReader(t)


class TestRaster(Base):
    def test_elevation_round_trip_and_overviews(self):
        net = small_network()
        m = tvrmap.MapBuilder()
        src = m.add_source("Test DEM", "Public domain", "Test", "2026")
        col0, row0 = 10800 * 69 + 100, 10800 * 46 + 30  # not on a tile edge
        values = corridor_raster()
        values[5][2 * 5] = -7  # negative elevations work too
        m.add_raster("Elevation", tvrmap.ELEVATION, 10800, col0, row0, values, source=src, levels=3)
        net.map = m
        t, r = self.write(net)
        stats = r.validate()
        self.assertEqual(stats[0]["levels"][0], sum(v is not None for row in values for v in row))
        got = {}
        for ti, tile in enumerate(r.tiles):
            if tile[4] != 0:
                continue
            vals = r.decode(ti)
            for j in range(256):
                for i in range(256):
                    if vals[j][i] is not None:
                        got[(tile[8] * 256 + i, tile[9] * 256 + j)] = vals[j][i]
        want = {(col0 + i, row0 + j): v for j, row in enumerate(values) for i, v in enumerate(row) if v is not None}
        self.assertEqual(got, want)
        # level 1: mean of the 4 x 4 block, rounded half up
        block = [v for (c, rr), v in want.items() if c // 4 == (col0 + 200) // 4 and rr // 4 == (row0 + 100) // 4]
        self.assertTrue(block)
        ti = next(i for i, tl in enumerate(r.tiles) if tl[4] == 1 and tl[8] == (col0 + 200) // 4 // 256
                  and tl[9] == (row0 + 100) // 4 // 256)
        vals = r.decode(ti)
        c, rr = (col0 + 200) // 4 % 256, (row0 + 100) // 4 % 256
        self.assertEqual(vals[rr][c], (2 * sum(block) + len(block)) // (2 * len(block)))
        # tile boxes match the grid
        lay = r.layers[0]
        self.assertEqual((lay[6], lay[7]), (10800, 3))
        lon_min = r.tiles[0][11] / t.cs
        self.assertAlmostEqual(lon_min, -180 + r.tiles[0][8] * 256 / 10800, delta=1e-5)

    def test_classes(self):
        net = small_network()
        m = tvrmap.MapBuilder()
        values = [[(i // 50 + j // 40) % 3 if (i + j) % 97 else None for i in range(400)] for j in range(300)]
        classes = [(111, "Spruce-fir", "7055"), (151, "Alpine turf", "7144"), (180, "Open water", "7292")]
        m.add_raster("Land cover", tvrmap.CLASSES, 3600, 3600 * 69, 3600 * 46, values, classes=classes, levels=2)
        net.map = m
        t, r = self.write(net)
        r.validate()
        self.assertEqual([c[0] for c in r.layer_classes(0)], [111, 151, 180])
        self.assertEqual(t.s(r.layer_classes(0)[0][2]), "7055")
        total = 0
        for ti, tile in enumerate(r.tiles):
            if tile[4] == 0:
                vals = r.decode(ti)
                for j in range(256):
                    for i in range(256):
                        jj, ii = tile[9] * 256 + j - 3600 * 46, tile[8] * 256 + i - 3600 * 69
                        if 0 <= jj < 300 and 0 <= ii < 400:
                            self.assertEqual(vals[j][i], values[jj][ii])
                            total += vals[j][i] is not None
        self.assertEqual(total, sum(v is not None for row in values for v in row))

    def test_full_tile_has_no_mask(self):
        vals = [[1000 + i - j for i in range(256)] for j in range(256)]
        mask = [[True] * 256 for _ in range(256)]
        raw, count = tvrmap.encode_raster_tile(tvrmap.ELEVATION, vals, mask)
        self.assertEqual(raw[0], 0)
        self.assertEqual(count, 65536)
        back, _, _ = tvrmap.decode_raster_tile(tvrmap.ELEVATION, raw)
        self.assertEqual(back, vals)
        # a plane is predicted exactly: one residual for the first cell, zeros after the edges
        self.assertLess(len(raw), 65536 + 600)


class TestVector(Base):
    def test_lines_areas_points(self):
        net = small_network()
        m = tvrmap.MapBuilder()
        osm = m.add_source("OpenStreetMap", "ODbL 1.0", "© OpenStreetMap contributors", "2026-11-18")
        path = [(-110.81 + i * 0.0003, 43.705 + 0.00005 * (i % 2)) for i in range(40)]
        m.add_vectors("Paths", tvrmap.LINES, 2700, [(201, "trail or footpath", "highway=path")],
                      [(0, "Side Trail", 0, [path])], source=osm, tolerances_m=(0.0, 10.0))
        outer = [(-110.80, 43.70), (-110.79, 43.70), (-110.79, 43.71), (-110.80, 43.71), (-110.80, 43.70)]
        hole = [(-110.797, 43.703), (-110.793, 43.703), (-110.795, 43.707)]
        m.add_vectors("Water", tvrmap.AREAS, 2700, [(351, "lake or pond", "")],
                      [(0, "Lake", 0, [outer, hole])], tolerances_m=(0.0,))
        m.add_vectors("Fires", tvrmap.AREAS, 2700, [(401, "wildfire", "Wildfire")],
                      [(0, "Test Fire", 1988, [outer])], tolerances_m=(0.0,))
        m.add_vectors("Points", tvrmap.POINTS, 2700, [(501, "trailhead", ""), (505, "peak", "natural=peak")],
                      [(1, "Peak", 3500, [[(-110.795, 43.705)]]), (0, "", 0, [[(-110.81, 43.705)]])],
                      tolerances_m=(0.0,))
        net.map = m
        t, r = self.write(net)
        r.validate()
        self.assertEqual(t.s(r.sources[0][2]), "© OpenStreetMap contributors")
        feats = r.decode(0)
        self.assertEqual(t.s(feats[0][1]), "Side Trail")
        want = [(tvr.rnd(lon * 1e5), tvr.rnd(lat * 1e5)) for lon, lat in path]
        self.assertEqual(feats[0][3], [want])
        coarse = r.decode(1)
        self.assertLess(len(coarse[0][3][0]), len(want))
        lake = r.decode(2)[0]
        self.assertEqual(len(lake[3]), 2)
        self.assertEqual(len(lake[3][0]), 4)  # closing point is implicit
        fire = r.decode(3)[0]
        self.assertEqual(fire[2], 1988)
        pts = r.decode(4)
        self.assertEqual(sorted((t.s(f[1]), f[2]) for f in pts), [("", 0), ("Peak", 3500)])
        self.assertEqual(r.layers[0][12:14], (0, 10000))  # tolerances in mm

    def test_feature_in_tile_of_its_center(self):
        net = small_network()
        m = tvrmap.MapBuilder()
        line = [(-110.999, 43.70), (-110.70, 43.70)]  # crosses several 2700-cell tiles
        m.add_vectors("Roads", tvrmap.LINES, 2700, [(214, "minor road", "")], [(0, "", 0, [line])],
                      tolerances_m=(0.0,))
        net.map = m
        t, r = self.write(net)
        r.validate()
        self.assertEqual(len(r.tiles), 1)
        cx = (r.tiles[0][11] + r.tiles[0][13]) // 2
        self.assertEqual(r.tiles[0][8], (cx + 180 * 10 ** 5) * 2700 // (256 * 10 ** 5))


class TestManifest(Base):
    def test_sample_is_reproduced(self):
        """testdata/map-sample/string-lake.tvr is what `tvr.py map` writes from the manifest."""
        out = os.path.join(self.tmp.name, "s.tvr")
        self.assertEqual(tvr.main(["map", TETON, os.path.join(SAMPLE, "manifest.json"), out]), 0)
        with open(out, "rb") as a, open(os.path.join(SAMPLE, "string-lake.tvr"), "rb") as b:
            self.assertEqual(a.read(), b.read())
        t = tvr.Tvr(out)
        t.validate()
        stats = tvrmap.MapReader(t).validate()
        self.assertEqual([st["name"] for st in stats],
                         ["Elevation", "Land cover", "Water areas", "Streams", "Roads", "Paths", "Points"])
        self.assertEqual(stats[3]["levels"], [8, 5])  # intermittent streams left out of level 1

    def test_attach_equals_writing_with_map(self):
        plain, with_map = os.path.join(self.tmp.name, "a.tvr"), os.path.join(self.tmp.name, "b.tvr")
        net = small_network()
        net.write(plain, levels_m=(10, 40))
        net.map = tvrmap.load_manifest(os.path.join(SAMPLE, "manifest.json"))
        net.write(with_map, levels_m=(10, 40))
        with open(plain, "rb") as a, open(with_map, "rb") as b:
            self.assertEqual(tvrmap.attach(a.read(), net.map), b.read())

    def test_attach_replaces_a_map(self):
        with open(os.path.join(SAMPLE, "string-lake.tvr"), "rb") as f:
            buf = f.read()
        m = tvrmap.MapBuilder()
        m.add_vectors("Points", tvrmap.POINTS, 2700, [(501, "trailhead", "")], [(0, "TH", 0, [[(-110.73, 43.79)]])],
                      tolerances_m=(0.0,))
        p = os.path.join(self.tmp.name, "r.tvr")
        with open(p, "wb") as f:
            f.write(tvrmap.attach(buf, m))
        t = tvr.Tvr(p)
        t.validate()
        r = tvrmap.MapReader(t)
        r.validate()
        self.assertEqual(len(r.layers), 1)
        with open(TETON, "rb") as f:
            self.assertEqual(tvr.Tvr(TETON).sections[b"GEOM"][0], t.sections[b"GEOM"][0])


class TestTetonMap(unittest.TestCase):
    def test_validates(self):
        t = tvr.Tvr(TETON_MAP)
        t.validate()
        r = tvrmap.MapReader(t)
        stats = r.validate()
        kinds = [s["kind"] for s in stats]
        self.assertEqual(kinds, [tvrmap.ELEVATION, tvrmap.CLASSES, tvrmap.AREAS, tvrmap.AREAS, tvrmap.LINES,
                                 tvrmap.LINES, tvrmap.LINES, tvrmap.POINTS])
        self.assertGreater(stats[0]["levels"][0], 1_000_000)
        self.assertLess(len(t.buf), 600_000)
        codes = {c[0] for c in r.classes}
        self.assertTrue(all(tvrmap.known_code(c) == c for c in codes))
        self.assertIn(501, codes)  # trailheads

    def test_trail_part_unchanged(self):
        """The map adds sections only: the trail is the same as in the file without map."""
        a, b = tvr.Tvr(TETON_MAP), tvr.Tvr(TETON)
        for typ in (b"NODE", b"EDGE", b"RTEL", b"LEVL", b"CHNK", b"GEOM"):
            self.assertEqual(a.sections[typ][0], b.sections[typ][0], typ)

    def test_reader_without_map_support_ignores_layers(self):
        with open(TETON_MAP, "rb") as f:
            buf = f.read()
        n = struct.unpack_from("<I", buf, 24)[0]
        flags = {bytes(buf[64 + 32 * i:68 + 32 * i]): struct.unpack_from("<I", buf, 68 + 32 * i)[0] for i in range(n)}
        for typ in tvrmap.MAP_SECTIONS:
            self.assertEqual(flags[typ], 0, typ)  # not critical
        types = [bytes(buf[64 + 32 * i:68 + 32 * i]) for i in range(n)]
        self.assertEqual(types[-2:], [b"GEOM", b"MDAT"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
