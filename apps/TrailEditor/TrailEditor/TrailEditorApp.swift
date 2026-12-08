import SwiftUI
import UniformTypeIdentifiers

@main
struct TrailEditorApp: App {
    var body: some Scene {
        DocumentGroup(newDocument: { TrailDocument() }) { file in
            EditorView(document: file.document)
        }
    }
}

extension UTType {
    /// Universal Trail Vector. The identifier is provisional (SPEC.md 13).
    static let tvr = UTType(exportedAs: "io.github.hun7tr.universal-trail-vector.tvr")
    static let gpx = UTType(importedAs: "com.topografix.gpx")
}
