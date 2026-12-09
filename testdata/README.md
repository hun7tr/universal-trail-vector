# Test data

| File | Content |
|------|---------|
| `teton-crest-trail.gpx` | Teton Crest Trail day plan: 4 tracks (day stages), 2,733 points with elevation |
| `teton-crest-trail.tvr` | The same track converted with the prototype's default settings |
| `teton-crest-trail-map.tvr` | The same trail with all map layers (SPEC.md 1.6) for a corridor of 1 km on each side: elevation, land cover, water, fire perimeters (none in this corridor), roads, paths and points |

Regenerate the `.tvr` file with:

```sh
python3 tools/prototype/tvr.py convert testdata/teton-crest-trail.gpx testdata/teton-crest-trail.tvr
```

The map file was written with `tools/prototype/tvrmap.py` from data prepared
outside this repository (clipping to the corridor needs GIS libraries). Its
trail sections are byte for byte those of `teton-crest-trail.tvr`.

## License of the data

The route geometry is © OpenStreetMap contributors and available under the
[Open Database License (ODbL) 1.0](https://opendatacommons.org/licenses/odbl/1-0/).
Elevation is sampled from SRTM. The ODbL, not the Apache License of this
repository, applies to the files in this folder.

The map layers of `teton-crest-trail-map.tvr` come from these sources, also
named in the file itself:

- Elevation: USGS 3D Elevation Program (3DEP), 1/3 arc-second, public domain.
- Land cover: LANDFIRE 2024 Existing Vegetation Type, public domain.
- Water: USGS National Hydrography Dataset, public domain.
- Fire perimeters: Monitoring Trends in Burn Severity (MTBS), public domain.
- Roads, paths and points: © OpenStreetMap contributors, ODbL 1.0, read
  through Overture Maps release 2026-11-18.0. Trailheads are derived from path
  ends close to roads and parking.
