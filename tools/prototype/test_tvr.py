#!/usr/bin/env python3
"""Tests for the .tvr prototype. Run: python3 tools/prototype/test_tvr.py"""
import importlib.util
import math
import os
import struct
import tempfile
import unittest
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("tvr", os.path.join(HERE, "tvr.py"))
tvr = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(tvr)
GPX = os.path.join(HERE, "..", "..", "testdata", "teton-crest-trail.gpx")


def run(*argv):
    assert tvr.main([str(a) for a in argv]) == 0, argv


def line(a, b, bend=0.0, n=25):
    """Points from a to b (lon, lat, ele), bulging sideways by `bend` degrees."""
    out = []
    for i in range(n + 1):
        t = i / n
        out.append((a[0] + (b[0] - a[0]) * t + bend * math.sin(math.pi * t),
                    a[1] + (b[1] - a[1]) * t,
                    a[2] + (b[2] - a[2]) * t))
    return out


S = (-110.00, 43.00, 2000.0)
J = (-110.00, 43.01, 2100.0)
E = (-110.00, 43.03, 2250.0)
F = (-109.98, 43.02, 2050.0)


def branching_network():
    net = tvr.Network(5, 0, True)
    trunk = net.add_line(line(S, J), "Trunk")
    west = net.add_line(line(J, E, -0.003), "West")
    east = net.add_line(line(J, E, +0.003), "East")
    branch = net.add_line(line(J, F), "Branch")
    return net, trunk, west, east, branch


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.tmp.cleanup()

    def path(self, name):
        return os.path.join(self.tmp.name, name)


class TestTeton(Base):
    def test_convert_and_validate(self):
        out = self.path("t.tvr")
        run("convert", GPX, out)
        t = tvr.Tvr(out)
        levels, _, _ = t.validate()
        self.assertEqual(len(t.edges), 4)
        self.assertEqual(len(t.nodes), 5)
        self.assertEqual(len(t.routes), 1)
        self.assertAlmostEqual(t.routes[0][7] / 1e6, 57.4, delta=0.1)
        self.assertLess(len(t.buf), 20_000)
        self.assertGreater(len(t.levels), 3)
        # coarser levels have fewer vertices
        counts = [sum(map(len, lv)) for lv in levels]
        self.assertEqual(counts, sorted(counts, reverse=True))

    def test_small_chunks(self):
        out = self.path("t.tvr")
        run("convert", GPX, out, "--chunk", 64)
        t = tvr.Tvr(out)
        t.validate()
        self.assertGreater(t.levels[0][2], 4 * 5)

    def test_lossless(self):
        out = self.path("t.tvr")
        run("convert", GPX, out, "--precision", 6, "--elevation-precision", 1, "--simplify", 0, "--levels", "")
        t = tvr.Tvr(out)
        levels, _, _ = t.validate()
        _, lines, _ = tvr.read_gpx(GPX)
        src = [(round(lon * 1e6), round(lat * 1e6), round(ele * 10)) for _, pts in lines for lon, lat, ele in pts]
        got = [v for vs in levels[0] for v in vs]
        self.assertEqual(got, src)

    def test_gpx_roundtrip(self):
        a, g, b = self.path("a.tvr"), self.path("a.gpx"), self.path("b.tvr")
        run("convert", GPX, a)
        run("togpx", a, g)
        run("convert", g, b, "--simplify", 0, "--levels", "")
        ta, tb = tvr.Tvr(a), tvr.Tvr(b)
        la, _, _ = ta.validate()
        lb, _, _ = tb.validate()
        joined = [v for vs in la[0] for v in vs]
        joined = [v for i, v in enumerate(joined) if i == 0 or v != joined[i - 1]]
        self.assertEqual(joined, lb[0][0])
        self.assertLessEqual(abs(ta.routes[0][7] - tb.routes[0][7]), 4)


class TestNetwork(Base):
    def test_peer_routes_and_alternates(self):
        net, trunk, west, east, branch = branching_network()
        main = net.add_route("Main", [(trunk, False), (west, False)])
        net.add_route("East alternate", [(east, False)], alternate_of=main)
        net.add_route("North branch", [(trunk, False), (branch, False)])
        net.add_route("Main southbound", [(west, True), (trunk, True)])
        out = self.path("n.tvr")
        net.write(out, levels_m=(10, 40))
        t = tvr.Tvr(out)
        t.validate()
        self.assertEqual(len(t.nodes), 4)  # S, J, E, F are shared
        self.assertEqual(t.routes[1][3], main + 1)  # alternate
        self.assertEqual(t.routes[2][3], 0)  # peer route, no hierarchy
        self.assertEqual(t.routes[0][7], t.routes[3][7])  # same length both ways
        self.assertEqual((t.routes[3][8], t.routes[3][9]), (t.routes[0][9], t.routes[0][8]))

    def test_disconnected_route_rejected(self):
        net, trunk, west, east, branch = branching_network()
        net.add_route("Broken", [(trunk, False), (east, True)])
        out = self.path("n.tvr")
        net.write(out)
        with self.assertRaisesRegex(tvr.TvrError, "do not connect"):
            tvr.Tvr(out).validate()

    def test_alternate_cycle_rejected(self):
        net, trunk, west, east, branch = branching_network()
        net.add_route("A", [(west, False)], alternate_of=1)
        net.add_route("B", [(east, False)], alternate_of=0)
        out = self.path("n.tvr")
        net.write(out)
        with self.assertRaisesRegex(tvr.TvrError, "cycle"):
            tvr.Tvr(out).validate()

    def test_route_with_gap(self):
        net, trunk, west, east, branch = branching_network()
        # West ends at E, Branch starts at J: the route jumps back with a gap
        net.add_route("With gap", [(trunk, False), (west, False), (branch, False, True)])
        out = self.path("n.tvr")
        net.write(out, levels_m=(160,))
        t = tvr.Tvr(out)
        t.validate()
        self.assertEqual(t.version, (0, 2))
        self.assertEqual([e[2] for e in t.route_entries(t.routes[0])], [False, False, True])
        self.assertEqual(t.routes[0][7], sum(t.edges[i][5] for i in (trunk, west, branch)))  # gap adds nothing
        g = self.path("n.gpx")
        run("togpx", out, g)
        with open(g) as f:
            text = f.read()
        self.assertEqual(text.count("<trkseg>"), 2 + 1)  # route in two pieces, East on its own

    def test_gap_on_first_entry_rejected(self):
        with self.assertRaises(AssertionError):
            net, trunk, *_ = branching_network()
            net.add_route("Bad", [(trunk, False, True)])

    def test_roles_groups_and_sections(self):
        net, trunk, west, east, branch = branching_network()
        main = net.add_route("Main", [(trunk, False), (west, False)], role=tvr.ROLE_MAIN)
        alts = net.add_route("Alternates", [], role=tvr.ROLE_GROUP)
        net.add_route("East", [(east, False)], alternate_of=main, role=tvr.ROLE_DETOUR, part_of=alts)
        net.add_route("To the hut", [(branch, False)], alternate_of=main, role=tvr.ROLE_ACCESS, part_of=alts)
        net.add_route("Section 1", [(trunk, False)], role=tvr.ROLE_SECTION, part_of=main)
        out = self.path("n.tvr")
        net.write(out, levels_m=(160,))
        t = tvr.Tvr(out)
        t.validate()
        self.assertEqual([t.role(r) for r in t.routes], [1, 6, 2, 4, 5])
        self.assertEqual([t.part_of(r) for r in t.routes], [None, None, alts, alts, main])
        grp = t.routes[alts]
        self.assertEqual((grp[5], grp[7], grp[8], grp[9]), (0, 0, 0, 0))
        g = self.path("n.gpx")
        run("togpx", out, g)  # the group has no track
        run("info", out)
        with open(g) as f:
            self.assertNotIn("<name>Alternates</name>", f.read())

    def test_group_needs_no_entries_and_others_need_some(self):
        net, trunk, *_ = branching_network()
        with self.assertRaises(AssertionError):
            net.add_route("Group with entries", [(trunk, False)], role=tvr.ROLE_GROUP)
        with self.assertRaises(AssertionError):
            net.add_route("Empty", [])

    def test_part_of_cycle_rejected(self):
        net, trunk, west, east, branch = branching_network()
        net.add_route("A", [(west, False)], role=tvr.ROLE_SECTION, part_of=1)
        net.add_route("B", [(east, False)], role=tvr.ROLE_SECTION, part_of=0)
        out = self.path("n.tvr")
        net.write(out)
        with self.assertRaisesRegex(tvr.TvrError, "part_of cycle"):
            tvr.Tvr(out).validate()

    def test_antimeridian(self):
        net = tvr.Network(5, 0, False)
        net.add_line([(179.9990 + i * 0.0001, -16.5, None) for i in range(10)]
                     + [(-179.9999 + i * 0.0001, -16.5, None) for i in range(10)], "Across", simplify_m=0)
        net.add_route("Across", [(0, False)])
        out = self.path("a.tvr")
        net.write(out, levels_m=())
        t = tvr.Tvr(out)
        levels, _, _ = t.validate()
        self.assertEqual(len(levels[0][0]), 20)
        self.assertAlmostEqual(t.edges[0][5] / 1000, 213.4, delta=1.0)  # meters, not 40,000 km
        self.assertEqual(t.chunks[0][1], 2 * 19)  # one byte per dx and dy


class TestCorruption(Base):
    def make(self):
        out = self.path("t.tvr")
        run("convert", GPX, out)
        with open(out, "rb") as f:
            return out, bytearray(f.read())

    def section_entry(self, buf, typ):
        n = struct.unpack_from("<I", buf, 24)[0]
        for i in range(n):
            pos = 64 + 32 * i
            if bytes(buf[pos:pos + 4]) == typ:
                return pos
        raise KeyError(typ)

    def patch_section(self, buf, typ, fn):
        """Lets fn change a section's bytes in place, then fixes its CRC."""
        pos = self.section_entry(buf, typ)
        off, length = struct.unpack_from("<QQ", buf, pos + 8)
        data = bytearray(buf[off:off + length])
        fn(data)
        buf[off:off + length] = data
        struct.pack_into("<I", buf, pos + 24, zlib.crc32(bytes(data)) & 0xFFFFFFFF)

    def reseal(self, buf):
        n = struct.unpack_from("<I", buf, 24)[0]
        crc = zlib.crc32(bytes(buf[:60]) + bytes(buf[64:64 + 32 * n])) & 0xFFFFFFFF
        struct.pack_into("<I", buf, 60, crc)

    def write(self, buf):
        p = self.path("bad.tvr")
        with open(p, "wb") as f:
            f.write(buf)
        return p

    def test_payload_corruption_detected(self):
        _, buf = self.make()
        buf[-3] ^= 0x40
        with self.assertRaisesRegex(tvr.TvrError, "CRC"):
            tvr.Tvr(self.write(buf))

    def test_section_table_corruption_detected(self):
        _, buf = self.make()
        buf[64 + 8] ^= 0x08  # offset of first section
        with self.assertRaisesRegex(tvr.TvrError, "header CRC"):
            tvr.Tvr(self.write(buf))

    def test_unknown_sections(self):
        _, buf = self.make()
        pos = self.section_entry(buf, b"TAGS")
        buf[pos:pos + 4] = b"XTRA"  # unknown, not critical: ignored
        self.reseal(buf)
        t = tvr.Tvr(self.write(buf))
        t.validate()
        self.assertTrue(any("XTRA" in w for w in t.warnings))
        struct.pack_into("<I", buf, pos + 4, 1)  # now critical: rejected
        self.reseal(buf)
        with self.assertRaisesRegex(tvr.TvrError, "unknown critical"):
            tvr.Tvr(self.write(buf))

    def test_wrong_major_version_rejected(self):
        _, buf = self.make()
        struct.pack_into("<H", buf, 8, 1)
        self.reseal(buf)
        with self.assertRaisesRegex(tvr.TvrError, "major version"):
            tvr.Tvr(self.write(buf))

    def test_unknown_draft_minor_rejected(self):
        _, buf = self.make()
        struct.pack_into("<H", buf, 10, 3)
        self.reseal(buf)
        with self.assertRaisesRegex(tvr.TvrError, "draft version 0.3"):
            tvr.Tvr(self.write(buf))

    def test_reads_version_0_1(self):
        path, buf = self.make()
        new = tvr.Tvr(path)

        def old_rtel(data):
            for i in range(0, len(data), 4):
                v = struct.unpack_from("<I", data, i)[0]
                self.assertFalse(v & 2)
                struct.pack_into("<I", data, i, (v >> 2) << 1 | (v & 1))
        self.patch_section(buf, b"RTEL", old_rtel)
        struct.pack_into("<H", buf, 10, 1)
        self.reseal(buf)
        old = tvr.Tvr(self.write(buf))
        old.validate()
        self.assertEqual(old.version, (0, 1))
        self.assertEqual(old.entries, new.entries)
        self.assertEqual(old.role(old.routes[0]), tvr.ROLE_NONE)

    def test_group_with_length_rejected(self):
        net, trunk, *_ = branching_network()
        net.add_route("Trunk", [(trunk, False)])
        net.add_route("Group", [], role=tvr.ROLE_GROUP)
        out = self.path("g.tvr")
        net.write(out, levels_m=())
        with open(out, "rb") as f:
            buf = bytearray(f.read())
        self.patch_section(buf, b"ROUT", lambda d: struct.pack_into("<Q", d, 48 + 32, 5))
        self.reseal(buf)
        with self.assertRaisesRegex(tvr.TvrError, "group has no entries"):
            tvr.Tvr(self.write(buf)).validate()


if __name__ == "__main__":
    unittest.main(verbosity=2)
