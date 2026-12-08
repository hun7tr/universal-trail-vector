import SwiftUI
import UniformTypeIdentifiers
import EditorCore

struct EditorView: View {
    @ObservedObject var document: TrailDocument
    @StateObject private var state = EditorState()
    @Environment(\.undoManager) private var undoManager
    @State private var gpxExport: GPXFile?
    @State private var exportingGPX = false
    @State private var importingFile = false

    var actions: EditorActions { EditorActions(document: document, state: state, undoManager: undoManager) }

    var body: some View {
        NavigationSplitView {
            SidebarView(document: document, state: state)
                .navigationSplitViewColumnWidth(min: 220, ideal: 270)
        } detail: {
            VStack(spacing: 0) {
                map
                Divider()
                StatusBar(document: document, state: state)
            }
            .overlay {
                if document.network.isEmpty { emptyState }
            }
            .inspector(isPresented: $state.showInspector) {
                InspectorView(document: document, state: state, actions: actions)
                    .inspectorColumnWidth(min: 260, ideal: 310, max: 440)
            }
        }
        .toolbar { toolbar }
        .fileExporter(isPresented: $exportingGPX, document: gpxExport, contentType: .gpx,
                      defaultFilename: document.network.name.isEmpty ? "Trail" : document.network.name) { result in
            if case .failure(let error) = result { state.errorMessage = error.localizedDescription }
        }
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [.gpx, .tvr]) { result in
            switch result {
            case .success(let url): actions.append(fileAt: url)
            case .failure(let error): state.errorMessage = error.localizedDescription
            }
        }
        .alert("Das geht so nicht", isPresented: Binding(get: { state.errorMessage != nil },
                                                         set: { if !$0 { state.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(state.errorMessage ?? "")
        }
    }

    private var map: some View {
        MapCanvas(network: document.network, selection: state.selection, hiddenRoutes: state.hiddenRoutes,
                  fixedTolerance: state.fixedTolerance, fitRequest: state.fitRequest, mapStyle: state.mapStyle,
                  cutStart: state.cutStart, lod: state.lod,
                  onSelect: { state.selection = $0 },
                  onMoveVertex: { actions.moveVertex($0, $1, $2) },
                  onMoveNode: { actions.moveNode($0, $1, onto: $2) },
                  onInsertVertex: { actions.insertVertex($0, after: $1, $2) },
                  onViewport: { tol, n, mpp in
                      state.displayedTolerance = tol
                      state.displayedVertices = n
                      state.metersPerPoint = mpp
                  })
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Noch kein Trail").font(.title2)
            Text("Öffne eine .tvr- oder GPX-Datei (⌘O) oder füge eine Datei hinzu.")
                .foregroundStyle(.secondary)
            Button("GPX oder .tvr hinzufügen …") { importingFile = true }
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { state.fitRequest += 1 } label: { Label("Ganzer Trail", systemImage: "arrow.up.left.and.arrow.down.right") }
                .help("Ganzen Trail zeigen")
                .keyboardShortcut("0", modifiers: .command)
        }
        ToolbarItemGroup {
            Picker("Detailstufe", selection: $state.fixedTolerance) {
                Text("Detail: automatisch").tag(Double?.none)
                ForEach(DisplayLevels.tolerances, id: \.self) { t in
                    Text("Detail: \(Format.tolerance(t))").tag(Double?.some(t))
                }
            }
            .help("Detailstufe der Linien. Automatisch wählt die gröbste Stufe, die bei diesem Zoom nicht sichtbar ist.")
            Picker("Karte", selection: $state.mapStyle) {
                ForEach(MapStyleChoice.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            Button { actions.splitAtSelectedVertex() } label: { Label("Teilen", systemImage: "scissors") }
                .disabled(!actions.canSplit)
                .help("Abschnitt am gewählten Punkt teilen (⌘T)")
                .keyboardShortcut("t", modifiers: .command)
            Button { actions.mergeAtSelectedNode() } label: { Label("Zusammenfügen", systemImage: "link") }
                .disabled(!actions.canMerge)
                .help("Die zwei Abschnitte am gewählten Knoten zu einem verbinden (⌘J)")
                .keyboardShortcut("j", modifiers: .command)
            Button { actions.deleteSelection() } label: { Label("Löschen", systemImage: "trash") }
                .disabled(!actions.canDelete)
                .help("Gewählten Punkt, Abschnitt oder Route löschen (⌘⌫)")
                .keyboardShortcut(.delete, modifiers: .command)

            Menu {
                Button("GPX oder .tvr hinzufügen …") { importingFile = true }
                Button("Als GPX exportieren …") {
                    if let data = actions.gpxData() {
                        gpxExport = GPXFile(data: data)
                        exportingGPX = true
                    }
                }
                .disabled(document.network.isEmpty)
            } label: {
                Label("Datei", systemImage: "square.and.arrow.up.on.square")
            }
            Button { state.showInspector.toggle() } label: { Label("Informationen", systemImage: "sidebar.right") }
        }
    }
}

struct StatusBar: View {
    @ObservedObject var document: TrailDocument
    @ObservedObject var state: EditorState

    var body: some View {
        HStack(spacing: 16) {
            Text("Detail \(Format.tolerance(state.displayedTolerance))\(state.fixedTolerance == nil ? " (auto)" : "")")
            Text("\(state.displayedVertices.formatted()) von \(document.network.vertexCount.formatted()) Punkten gezeichnet")
            Spacer()
            Text(hint).foregroundStyle(.secondary).lineLimit(1)
        }
        .font(.callout)
        .monospacedDigit()
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    var hint: String {
        switch state.selection {
        case .edge, .vertex:
            if !state.handlesVisible { return "Zum Bearbeiten der Punkte näher heranzoomen" }
            if state.cutStart != nil { return "Endpunkt wählen, dann „Bis hier ausschneiden“" }
            return "Punkte ziehen zum Verschieben · ⌥-Klick fügt einen Punkt ein"
        case .node:
            return "Knoten ziehen; auf einen anderen Knoten ziehen verbindet beide"
        default:
            return "Klick auf eine Linie wählt einen Abschnitt"
        }
    }
}
