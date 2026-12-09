import SwiftUI
import Charts
import EditorCore

/// Details and commands for the selection; without a selection, the trail
/// and file settings.
struct InspectorView: View {
    @ObservedObject var document: TrailDocument
    @ObservedObject var state: EditorState
    let actions: EditorActions

    var network: TrailNetwork { document.network }

    var body: some View {
        Form {
            switch state.selection {
            case .route(let id):
                if let r = network.route(id) { RouteInspector(route: r, network: network, actions: actions) } else { TrailInspector(document: document, state: state, actions: actions) }
            case .edge(let id):
                if let e = network.edge(id) { EdgeInspector(edge: e, network: network, actions: actions) } else { TrailInspector(document: document, state: state, actions: actions) }
            case .vertex(let id, let index):
                if let e = network.edge(id), e.points.indices.contains(index) {
                    VertexInspector(edge: e, index: index, state: state, actions: actions)
                    EdgeInspector(edge: e, network: network, actions: actions)
                } else { TrailInspector(document: document, state: state, actions: actions) }
            case .node(let id):
                if let n = network.node(id) { NodeInspector(node: n, network: network, state: state, actions: actions) } else { TrailInspector(document: document, state: state, actions: actions) }
            case nil:
                TrailInspector(document: document, state: state, actions: actions)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Trail and file

struct TrailInspector: View {
    @ObservedObject var document: TrailDocument
    @ObservedObject var state: EditorState
    let actions: EditorActions
    @State private var simplifyTolerance = 1.0
    @State private var levelsText = ""
    @State private var preview: TVRFileInfo?
    @State private var previewError: String?
    @State private var computing = false

    var network: TrailNetwork { document.network }

    var body: some View {
        Section("Trail") {
            TextField("Name", text: tagBinding("name"))
            TextField("Beschreibung", text: tagBinding("description"), axis: .vertical)
            TextField("Quelle / Attribution", text: tagBinding("attribution"))
            TextField("Lizenz", text: tagBinding("license"))
            let total = network.edges.reduce(0.0) { $0 + network.length(of: $1) }
            LabeledContent("Länge aller Abschnitte", value: Format.km(total))
            LabeledContent("Routen / Abschnitte / Knoten", value: "\(network.routes.count) / \(network.edges.count) / \(network.nodes.count)")
            LabeledContent("Punkte (volle Auflösung)", value: network.vertexCount.formatted())
        }

        let problems = network.problems()
        if !problems.isEmpty {
            Section("Probleme") {
                ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
        }

        Section("Detailstufen (Anzeige)") {
            ForEach(Array(state.lod.counts(for: network).enumerated()), id: \.offset) { _, level in
                LabeledContent(Format.tolerance(level.tolerance), value: "\(level.vertices.formatted()) Punkte")
            }
        }

        Section("Vereinfachen") {
            HStack {
                TextField("Toleranz", value: $simplifyTolerance, format: .number)
                    .frame(width: 70)
                Text("m")
                Spacer()
                Button("Ganzen Trail vereinfachen") { actions.simplify(edges: nil, tolerance: simplifyTolerance) }
            }
            Text("Entfernt Punkte, die weniger als die Toleranz von der Linie abweichen (Douglas–Peucker, mit Höhe). Rückgängig mit ⌘Z.")
                .font(.caption).foregroundStyle(.secondary)
        }

        Section("Datei") {
            if let info = document.fileInfo {
                LabeledContent("Größe auf der Platte", value: Format.bytes(info.byteCount))
                LabeledContent("Formatversion", value: "\(info.versionMajor).\(info.versionMinor)")
                ForEach(Array(info.levels.enumerated()), id: \.offset) { i, l in
                    LabeledContent("Stufe \(i) (\(Format.tolerance(l.toleranceMeters)))",
                                   value: "\(l.vertexCount.formatted()) Punkte · \(Format.bytes(l.payloadBytes))")
                }
                ForEach(info.warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
            } else {
                Text(document.importedFromGPX ? "Aus GPX geöffnet, noch nicht als .tvr gesichert." : "Noch nicht gesichert.")
                    .foregroundStyle(.secondary)
            }
        }

        Section("Speichern als .tvr") {
            Picker("Raster", selection: optionBinding(\.coordPrecision)) {
                Text("10⁻⁵° (≈ 1,1 m)").tag(5)
                Text("10⁻⁶° (≈ 0,11 m)").tag(6)
                Text("10⁻⁷° (≈ 1 cm)").tag(7)
            }
            Picker("Höhe", selection: optionBinding(\.elevationPrecision)) {
                Text("1 m").tag(0)
                Text("0,1 m").tag(1)
                Text("1 cm").tag(2)
            }
            TextField("Detailstufen (m)", text: $levelsText)
                .onSubmit(applyLevels)
                .onAppear { levelsText = document.writeOptions.levelTolerances.map { String(format: "%g", $0) }.joined(separator: ", ") }
            Stepper("Punkte pro Chunk: \(document.writeOptions.maxChunkVertices)",
                    value: optionBinding(\.maxChunkVertices), in: 64...65536, step: 256)
            HStack {
                Button(computing ? "Berechne …" : "Dateigröße berechnen") { computePreview() }
                    .disabled(computing || network.isEmpty)
                if let preview {
                    Text("\(Format.bytes(preview.byteCount)), \(preview.levels.count) Stufen")
                        .monospacedDigit()
                }
            }
            if let previewError { Text(previewError).font(.caption).foregroundStyle(.red) }
        }
    }

    private func tagBinding(_ key: String) -> Binding<String> {
        Binding(get: { document.network.tags[key] ?? "" },
                set: { value in
                    actions.perform("Trail-Angaben ändern") { $0.tags[key] = value.isEmpty ? nil : value }
                })
    }

    private func optionBinding<T>(_ path: WritableKeyPath<TVRWriteOptions, T>) -> Binding<T> {
        Binding(get: { document.writeOptions[keyPath: path] },
                set: { value in
                    var o = document.writeOptions
                    o[keyPath: path] = value
                    document.setWriteOptions(o, undoManager: actions.undoManager)
                    preview = nil
                })
    }

    private func applyLevels() {
        let values = levelsText.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" })
            .compactMap { Double($0.replacingOccurrences(of: ",", with: ".")) }
            .filter { $0 > 0 }
        var o = document.writeOptions
        o.levelTolerances = Array(Set(values)).sorted()
        document.setWriteOptions(o, undoManager: actions.undoManager)
        levelsText = o.levelTolerances.map { String(format: "%g", $0) }.joined(separator: ", ")
        preview = nil
    }

    private func computePreview() {
        computing = true
        previewError = nil
        let net = network, options = document.writeOptions, codec = document.codec
        Task.detached {
            let result = Result { try codec.readTVR(codec.writeTVR(net, options: options)).info }
            await MainActor.run {
                computing = false
                switch result {
                case .success(let info): preview = info
                case .failure(let error): previewError = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Route

struct RouteInspector: View {
    let route: TrailRoute
    let network: TrailNetwork
    let actions: EditorActions

    var body: some View {
        Section("Route") {
            TextField("Name", text: Binding(get: { route.name },
                                            set: { v in actions.perform("Route umbenennen") { try $0.renameRoute(route.id, to: v) } }))
            Picker("Art", selection: Binding(get: { route.alternateOf },
                                             set: { v in actions.perform("Route als Alternative") { try $0.setAlternate(route.id, of: v) } })) {
                Text("Gleichrangig").tag(TrailID?.none)
                ForEach(network.routes.filter { $0.id != route.id }) { r in
                    Text("Alternative zu „\(r.name)“").tag(TrailID?.some(r.id))
                }
            }
            Picker("Rolle", selection: Binding(get: { route.role },
                                               set: { v in actions.perform("Rolle der Route") { try $0.setRole(route.id, to: v) } })) {
                // a group has no edges of its own, every other route has some
                ForEach(TrailRouteRole.allCases.filter { ($0 == .group) == route.entries.isEmpty }, id: \.self) { r in
                    Text(r.label).tag(r)
                }
            }
            Picker("Teil von", selection: Binding(get: { route.partOf },
                                                  set: { v in actions.perform("Route zuordnen") { try $0.setPartOf(route.id, of: v) } })) {
                Text("Nichts").tag(TrailID?.none)
                ForEach(network.routes.filter { $0.id != route.id }) { r in
                    Text(r.role == .group ? "Gruppe „\(r.name)“" : "„\(r.name)“").tag(TrailID?.some(r.id))
                }
            }
            let ad = network.ascentDescent(of: route)
            LabeledContent("Länge", value: Format.km(network.length(of: route)))
            LabeledContent("Aufstieg / Abstieg", value: "\(Format.meters(ad.up)) / \(Format.meters(ad.down))")
            LabeledContent("Abschnitte", value: "\(route.entries.count)")
        }
        ProfileSection(points: network.points(of: route))
        Section("Abschnitte der Route") {
            ForEach(Array(route.entries.enumerated()), id: \.offset) { i, entry in
                let e = network.edge(entry.edge)
                HStack {
                    Text("\(i + 1). \(e?.name.isEmpty == false ? e!.name : "Abschnitt")")
                    if entry.gapBefore { Image(systemName: "scissors").help("Lücke davor: die Route geht an anderer Stelle weiter") }
                    if entry.reversed { Image(systemName: "arrow.uturn.backward").help("rückwärts begangen") }
                    Spacer()
                    if let e { Text(Format.km(network.length(of: e))).foregroundStyle(.secondary) }
                    if i == 0 || i == route.entries.count - 1 {
                        Button { actions.remove(edge: entry.edge, from: route.id) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .help("Aus der Route entfernen")
                    }
                }
            }
            Text("Abschnitte fügst du hinzu, indem du einen Abschnitt wählst und „Zu Route hinzufügen“ nutzt.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section {
            Button("Route löschen", role: .destructive) { actions.perform("Route löschen") { try $0.deleteRoute(route.id) } }
        }
    }
}

// MARK: - Edge

struct EdgeInspector: View {
    let edge: TrailEdge
    let network: TrailNetwork
    let actions: EditorActions
    @State private var tolerance = 2.0

    var body: some View {
        Section("Abschnitt") {
            TextField("Name", text: Binding(get: { edge.name },
                                            set: { v in actions.perform("Abschnitt umbenennen") { try $0.renameEdge(edge.id, to: v) } }))
            let ad = Geodesy.ascentDescent(edge.points)
            LabeledContent("Länge", value: Format.km(network.length(of: edge)))
            LabeledContent("Punkte", value: edge.points.count.formatted())
            LabeledContent("Aufstieg / Abstieg", value: "\(Format.meters(ad.up)) / \(Format.meters(ad.down))")
            LabeledContent("Routen", value: network.routes(using: edge.id).map(\.name).joined(separator: ", "))
            LabeledContent("Id", value: String(edge.id, radix: 16))
        }
        Section("Bearbeiten") {
            Button("Richtung umkehren") { actions.reverse(edge.id) }
            Button("Neue Route aus diesem Abschnitt") { actions.newRoute(from: edge.id) }
            Menu("Zu Route hinzufügen") {
                ForEach(network.routes) { r in
                    Button(r.name.isEmpty ? "Route" : r.name) { actions.add(edge: edge.id, to: r.id) }
                }
            }
            .disabled(network.routes.isEmpty)
            HStack {
                TextField("Toleranz", value: $tolerance, format: .number).frame(width: 60)
                Text("m")
                Button("Abschnitt vereinfachen") { actions.simplify(edges: [edge.id], tolerance: tolerance) }
            }
            Button("Abschnitt löschen", role: .destructive) { actions.perform("Abschnitt löschen") { try $0.deleteEdge(edge.id) } }
        }
        ProfileSection(points: edge.points)
    }
}

// MARK: - Vertex and node

struct VertexInspector: View {
    let edge: TrailEdge
    let index: Int
    @ObservedObject var state: EditorState
    let actions: EditorActions

    var body: some View {
        let p = edge.points[index]
        let inner = index > 0 && index < edge.points.count - 1
        Section("Punkt \(index + 1) von \(edge.points.count)") {
            LabeledContent("Position", value: Format.coord(p))
            Button("Abschnitt hier teilen") { actions.splitAtSelectedVertex() }.disabled(!inner)
            Button("Punkt löschen") { actions.deleteSelection() }.disabled(!inner)
            if let cut = state.cutStart, cut.edge == edge.id {
                Button("Bis hier ausschneiden") { actions.cutToSelectedVertex() }.disabled(!actions.canCut)
                Button("Ausschneiden abbrechen") { state.cutStart = nil }
            } else {
                Button("Ausschneiden ab hier …") { actions.markCutStart() }
                    .help("Markiert den Anfang. Dann den Endpunkt wählen und „Bis hier ausschneiden“.")
            }
        }
    }
}

struct NodeInspector: View {
    let node: TrailNode
    let network: TrailNetwork
    @ObservedObject var state: EditorState
    let actions: EditorActions

    var body: some View {
        let edges = network.edges(at: node.id)
        let degree = network.degree(of: node.id)
        Section(degree >= 3 ? "Abzweigung" : degree == 1 ? "Endpunkt" : "Knoten") {
            LabeledContent("Position", value: Format.coord(node.coord))
            LabeledContent("Abschnitte hier", value: "\(degree)")
            ForEach(edges) { e in
                Button(e.name.isEmpty ? "Abschnitt" : e.name) { state.selection = .edge(e.id) }
                    .buttonStyle(.link)
            }
            Button("Abschnitte hier zusammenfügen") { actions.mergeAtSelectedNode() }.disabled(!actions.canMerge)
            Text("Ziehe einen Knoten auf einen anderen, um zwei Linien zu einem Netz mit Abzweigung zu verbinden.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Elevation profile

struct ProfileSection: View {
    let points: [Coordinate]

    struct Sample: Identifiable {
        var id: Int
        var km: Double
        var ele: Double
    }

    var samples: [Sample] {
        guard points.count > 1, points.allSatisfy({ $0.ele != nil }) else { return [] }
        let cum = Geodesy.cumulative(points)
        let step = max(1, points.count / 600)
        var out: [Sample] = []
        for i in stride(from: 0, to: points.count, by: step) { out.append(Sample(id: i, km: cum[i] / 1000, ele: points[i].ele!)) }
        if out.last?.id != points.count - 1 { out.append(Sample(id: points.count - 1, km: cum.last! / 1000, ele: points.last!.ele!)) }
        return out
    }

    var body: some View {
        let s = samples
        let minEle = s.map(\.ele).min() ?? 0
        if !s.isEmpty {
            Section("Höhenprofil") {
                Chart(s) { sample in
                    AreaMark(x: .value("km", sample.km), yStart: .value("min", minEle), yEnd: .value("Höhe", sample.ele))
                        .foregroundStyle(.linearGradient(colors: [.accentColor.opacity(0.35), .accentColor.opacity(0.05)],
                                                         startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("km", sample.km), y: .value("Höhe", sample.ele))
                        .foregroundStyle(Color.accentColor)
                }
                .chartYScale(domain: .automatic(includesZero: false))
                .chartXAxisLabel("km")
                .chartYAxisLabel("m")
                .frame(height: 140)
            }
        }
    }
}
