# Trail Editor (macOS)

A macOS app for viewing and editing `.tvr` trail networks: open `.tvr` or GPX,
see the whole trail at any zoom with levels of detail, edit vertices, split,
merge and cut sections, build routes and alternates, and save as `.tvr` or
export GPX.

Status: first working draft (roadmap step 4). It reads and writes `.tvr`
through a Swift port of the Python prototype until the `UniversalTrailVector`
package is ready (see "File access" below).

## Build and run

Requirements: macOS 14 or newer, Xcode 16 or newer.

1. Open `apps/TrailEditor/TrailEditor.xcodeproj` in Xcode.
2. Choose the scheme **TrailEditor** and **My Mac**, then Run (⌘R).
3. In the app: File > Open (⌘O) and pick `testdata/teton-crest-trail.gpx` or
   `testdata/teton-crest-trail.tvr`.

The app is signed to run locally and not sandboxed, so no developer team is
needed. Tests of the editing core run without Xcode:

```sh
swift test --package-path apps/TrailEditor/EditorCore
```

## Using it

| What | How |
|---|---|
| Select a section | Click a line on the map, or pick it in the sidebar |
| Select a point | Select a section, zoom in until handles appear, click a handle |
| Move a point or node | Drag the handle (selected section) or the node |
| Join two lines into a network | Drag an end node onto another node |
| Insert a point | ⌥-click on the selected section |
| Split a section | Select an inner point, ⌘T |
| Merge two sections | Select the node between them, ⌘J |
| Cut out a piece | Select a point, "Ausschneiden ab hier …", select the end point, "Bis hier ausschneiden" |
| Delete | ⌘⌫ (point, section or route) |
| Routes and alternates | Section inspector: "Neue Route aus diesem Abschnitt", "Zu Route hinzufügen"; route inspector: "Art" = peer or alternate of another route |
| Add a second file (e.g. an alternate as GPX) | Toolbar "Datei" > "GPX oder .tvr hinzufügen …"; ends at the same position become shared nodes |
| Level of detail | Toolbar picker; "automatisch" picks the coarsest level not visible at the current zoom |
| File size before saving | Inspector without selection: "Dateigröße berechnen" |
| Undo | ⌘Z for every edit |

On the map, colors are routes, dashed lines are alternates, orange dots are
junctions (three or more sections), dark dots are trail ends.

## Structure

```
apps/TrailEditor/
  TrailEditor.xcodeproj   Xcode project (folder-synchronized, Xcode 16+)
  Info.plist              document types: .tvr (owner), GPX (viewer)
  TrailEditor/            SwiftUI app: document, map (MKMapView), sidebar, inspector
  EditorCore/             Swift package, Foundation only, tested on Linux and macOS
    Model.swift           editable network: nodes, edges, routes, tags (with stable ids)
    Editing.swift         edit operations that keep the network valid
    LevelOfDetail.swift   display levels (nested Douglas–Peucker, as in the spec)
    TrailCodec.swift      the interface to the file format
    GPX.swift             GPX import/export
    Prototype/            .tvr reader/writer, port of tools/prototype/tvr.py
```

## File access

The app only uses the `TrailCodec` protocol (`EditorCore/TrailCodec.swift`).
`TrailCodecs.current` returns `PrototypeCodec` today. When the
`UniversalTrailVector` package is ready, add it as a dependency of
`EditorCore`, write a small adapter that implements `TrailCodec`, and return
it from `TrailCodecs.current`. Nothing in the app has to change.

Unlike the prototype's converter, the editor never simplifies level 0 when
saving: saving twice gives the same file. Simplification is an explicit,
undoable command. Files written by the editor are checked with the Python
prototype in CI (`.github/workflows/editor.yml`).

## Kurzanleitung (Deutsch)

`apps/TrailEditor/TrailEditor.xcodeproj` in Xcode öffnen, Schema
**TrailEditor** und **My Mac** wählen, ⌘R. Dann eine GPX- oder .tvr-Datei
öffnen. Linie anklicken wählt einen Abschnitt; näher heranzoomen zeigt die
Punkte zum Ziehen. ⌘T teilt am gewählten Punkt, ⌘J fügt am gewählten Knoten
zusammen, ⌘⌫ löscht, ⌘Z macht alles rückgängig. Gespeichert wird als `.tvr`,
GPX-Export über das Menü „Datei“ in der Werkzeugleiste.
