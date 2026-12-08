# Test data

| File | Content |
|------|---------|
| `teton-crest-trail.gpx` | Teton Crest Trail day plan: 4 tracks (day stages), 2,733 points with elevation |
| `teton-crest-trail.tvr` | The same track converted with the prototype's default settings |

Regenerate the `.tvr` file with:

```sh
python3 tools/prototype/tvr.py convert testdata/teton-crest-trail.gpx testdata/teton-crest-trail.tvr
```

## License of the data

The route geometry is © OpenStreetMap contributors and available under the
[Open Database License (ODbL) 1.0](https://opendatacommons.org/licenses/odbl/1-0/).
Elevation is sampled from SRTM. The ODbL, not the Apache License of this
repository, applies to the files in this folder.
