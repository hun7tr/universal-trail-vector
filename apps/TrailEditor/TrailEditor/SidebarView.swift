import SwiftUI
import EditorCore

/// Routes and edges. Routes with a color are peers; a dashed line and
/// "Alternative zu …" mark alternates.
struct SidebarView: View {
    @ObservedObject var document: TrailDocument
    @ObservedObject var state: EditorState

    var network: TrailNetwork { document.network }

    var body: some View {
        List(selection: $state.selection) {
            Section("Routen") {
                if network.routes.isEmpty {
                    Text("Keine Routen").foregroundStyle(.secondary)
                }
                ForEach(Array(network.routes.enumerated()), id: \.element.id) { index, route in
                    routeRow(route, index: index).tag(Selection.route(route.id))
                }
            }
            Section("Abschnitte") {
                ForEach(Array(network.edges.enumerated()), id: \.element.id) { index, edge in
                    edgeRow(edge, index: index).tag(Selection.edge(edge.id))
                }
            }
            Section("Netz") {
                LabeledContent("Knoten", value: "\(network.nodes.count)")
                LabeledContent("Abzweigungen", value: "\(network.nodes.filter { network.degree(of: $0.id) >= 3 }.count)")
                LabeledContent("Punkte", value: network.vertexCount.formatted())
            }
        }
        .listStyle(.sidebar)
    }

    private func routeRow(_ route: TrailRoute, index: Int) -> some View {
        let hidden = state.hiddenRoutes.contains(route.id)
        return HStack(spacing: 8) {
            RouteSwatch(color: Color(nsColor: RoutePalette.color(forRouteAt: index)), dashed: route.alternateOf != nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(route.name.isEmpty ? "Route \(index + 1)" : route.name).lineLimit(1)
                Group {
                    if let parent = route.alternateOf.flatMap(network.route) {
                        Text("Alternative zu „\(parent.name)“ · \(Format.km(network.length(of: route)))")
                    } else {
                        Text(Format.km(network.length(of: route)))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                if hidden { state.hiddenRoutes.remove(route.id) } else { state.hiddenRoutes.insert(route.id) }
            } label: {
                Image(systemName: hidden ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .help(hidden ? "Einblenden" : "Ausblenden")
        }
        .opacity(hidden ? 0.5 : 1)
    }

    private func edgeRow(_ edge: TrailEdge, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(edge.name.isEmpty ? "Abschnitt \(index + 1)" : edge.name).lineLimit(1)
            Text("\(Format.km(network.length(of: edge))) · \(edge.points.count) Punkte · \(network.routes(using: edge.id).count) Routen")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct RouteSwatch: View {
    var color: Color
    var dashed: Bool

    var body: some View {
        Canvas { ctx, size in
            var p = Path()
            p.move(to: CGPoint(x: 0, y: size.height / 2))
            p.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: dashed ? [4, 3] : []))
        }
        .frame(width: 22, height: 10)
    }
}
