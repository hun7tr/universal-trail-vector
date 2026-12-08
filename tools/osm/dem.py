"""Elevation lookup from SRTM-style 1x1 degree .hgt tiles.

By default the tiles come from the AWS Terrain Tiles open dataset ("skadi" layout,
https://registry.opendata.aws/terrain-tiles/), 1 arc-second where available.
Tiles are cached in a directory, so a second run works offline.

Usage as a library:
    dem = Dem("cache/dir")
    ele = dem.elevation(lon, lat)   # meters, bilinear, or None outside data
"""
import gzip
import math
import os
import struct
import sys
import urllib.request
from array import array

SKADI_URL = "https://s3.amazonaws.com/elevation-tiles-prod/skadi/{ns}/{name}.hgt.gz"
ATTRIBUTION = ("Elevation: AWS Terrain Tiles (Mapzen), containing 3DEP, SRTM and GMTED2010 "
               "data courtesy of the U.S. Geological Survey")


def tile_name(lon, lat):
    la, lo = math.floor(lat), math.floor(lon)
    ns = ("N" if la >= 0 else "S") + "%02d" % abs(la)
    ew = ("E" if lo >= 0 else "W") + "%03d" % abs(lo)
    return ns, ns + ew


class Dem:
    def __init__(self, cache_dir, url=SKADI_URL, download=True):
        self.cache_dir, self.url, self.download = cache_dir, url, download
        os.makedirs(cache_dir, exist_ok=True)
        self.tiles = {}

    def _load(self, lon, lat):
        ns, name = tile_name(lon, lat)
        if name in self.tiles:
            return self.tiles[name]
        path = os.path.join(self.cache_dir, name + ".hgt.gz")
        if not os.path.exists(path) and self.download:
            print("downloading", name, file=sys.stderr)
            try:
                with urllib.request.urlopen(self.url.format(ns=ns, name=name), timeout=120) as r:
                    data = r.read()
                with open(path + ".part", "wb") as f:
                    f.write(data)
                os.replace(path + ".part", path)
            except Exception as e:  # ocean tiles do not exist
                print("  no tile", name, e, file=sys.stderr)
        tile = None
        if os.path.exists(path):
            raw = gzip.open(path).read()
            n = int(round(math.sqrt(len(raw) // 2)))
            assert n * n * 2 == len(raw), name
            a = array("h")
            a.frombytes(raw)
            if sys.byteorder == "little":
                a.byteswap()  # .hgt is big-endian
            tile = (n, a)
        self.tiles[name] = tile
        return tile

    def elevation(self, lon, lat):
        tile = self._load(lon, lat)
        if tile is None:
            return None
        n, a = tile
        # row 0 is the northern edge, column 0 the western edge
        fx = (lon - math.floor(lon)) * (n - 1)
        fy = (math.floor(lat) + 1 - lat) * (n - 1)
        x0, y0 = min(int(fx), n - 2), min(int(fy), n - 2)
        tx, ty = fx - x0, fy - y0
        v = [a[(y0 + dy) * n + x0 + dx] for dy in (0, 1) for dx in (0, 1)]
        good = [(val, (1 - tx if dx == 0 else tx) * (1 - ty if dy == 0 else ty))
                for val, (dy, dx) in zip(v, ((0, 0), (0, 1), (1, 0), (1, 1))) if val != -32768]
        if not good:
            return None
        w = sum(g[1] for g in good)
        return sum(val * wt for val, wt in good) / w if w > 0 else float(good[0][0])
