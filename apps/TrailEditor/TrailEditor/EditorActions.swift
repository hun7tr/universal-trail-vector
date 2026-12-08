import SwiftUI
import EditorCore

/// The editor's commands. Every change goes through `TrailDocument.edit`, so
/// it can be undone, and a failed edit changes nothing and shows its reason.
struct EditorActions {
    let document: TrailDocument
    let state: EditorState
    let undoManager: UndoManager?

    var network: TrailNetwork { document.network }

    @discardableResult
    func perform(_ name: String, _ change: (inout TrailNetwork) throws -> Void) -> Bool {
        do {
            try document.edit(name, undoManager: undoManager, change)
            return true
        } catch {
            state.errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: Map interactions

    func moveVertex(_ edge: TrailID, _ index: Int, _ c: Coordinate) {
        perform("Punkt verschieben") { try $0.moveVertex(edge: edge, index: index, to: c) }
        state.selection = .vertex(edge: edge, index: index)
    }

    /// Moves a node; dropped onto another node, the two are joined (this is
    /// how separate lines become branches of one network).
    func moveNode(_ node: TrailID, _ c: Coordinate, onto target: TrailID?) {
        if let target {
            if perform("Knoten verbinden", { try $0.mergeNode(node, into: target) }) {
                state.selection = .node(target)
            }
        } else {
            perform("Knoten verschieben") { try $0.moveNode(node, to: c) }
            state.selection = .node(node)
        }
    }

    func insertVertex(_ edge: TrailID, after index: Int, _ c: Coordinate) {
        if perform("Punkt einfügen", { try $0.insertVertex(edge: edge, after: index, at: c) }) {
            state.selection = .vertex(edge: edge, index: index + 1)
        }
    }

    // MARK: Selection commands

    var canSplit: Bool {
        guard case .vertex(let e, let i) = state.selection, let edge = network.edge(e) else { return false }
        return i > 0 && i < edge.points.count - 1
    }

    func splitAtSelectedVertex() {
        guard case .vertex(let e, let i) = state.selection else { return }
        var result: (TrailID, TrailID)?
        if perform("Abschnitt teilen", { result = try $0.splitEdge(e, at: i) }), let parts = result,
           let node = document.network.edge(parts.0)?.end {
            state.selection = .node(node)
        }
    }

    var canMerge: Bool {
        guard case .node(let n) = state.selection else { return false }
        return network.degree(of: n) == 2 && network.edges(at: n).count == 2
    }

    func mergeAtSelectedNode() {
        guard case .node(let n) = state.selection else { return }
        var merged: TrailID?
        if perform("Abschnitte zusammenfügen", { merged = try $0.mergeEdges(at: n) }), let merged {
            state.selection = .edge(merged)
        }
    }

    var canDelete: Bool {
        switch state.selection {
        case .vertex(let e, let i):
            guard let edge = network.edge(e) else { return false }
            return i > 0 && i < edge.points.count - 1
        case .edge, .route: return true
        default: return false
        }
    }

    func deleteSelection() {
        switch state.selection {
        case .vertex(let e, let i):
            if perform("Punkt löschen", { try $0.deleteVertex(edge: e, index: i) }) {
                state.selection = .edge(e)
            }
        case .edge(let e):
            if perform("Abschnitt löschen", { try $0.deleteEdge(e) }) { state.selection = nil }
        case .route(let r):
            if perform("Route löschen", { try $0.deleteRoute(r) }) { state.selection = nil }
        default:
            break
        }
    }

    func reverse(_ edge: TrailID) {
        perform("Richtung umkehren") { try $0.reverseEdge(edge) }
    }

    func newRoute(from edge: TrailID) {
        let name = network.edge(edge)?.name ?? ""
        var id: TrailID?
        if perform("Neue Route", { id = try $0.addRoute(name: name.isEmpty ? "Neue Route" : name, edge: edge) }), let id {
            state.selection = .route(id)
        }
    }

    func add(edge: TrailID, to route: TrailID) {
        perform("Zur Route hinzufügen") { try $0.extendRoute(route, with: edge) }
    }

    func remove(edge: TrailID, from route: TrailID) {
        perform("Aus Route entfernen") { try $0.removeFromRouteEnd(route, edge: edge) }
    }

    // MARK: Cut out a section

    func markCutStart() {
        guard case .vertex(let e, let i) = state.selection else { return }
        state.cutStart = (e, i)
    }

    var canCut: Bool {
        guard let start = state.cutStart, case .vertex(let e, let i) = state.selection else { return false }
        return start.edge == e && start.index != i
    }

    func cutToSelectedVertex() {
        guard let start = state.cutStart, case .vertex(let e, let i) = state.selection, start.edge == e else { return }
        if perform("Abschnitt ausschneiden", { try $0.cutSection(edge: e, from: start.index, to: i) }) {
            state.cutStart = nil
            state.selection = nil
        }
    }

    // MARK: Whole trail

    func simplify(edges: Set<TrailID>?, tolerance: Double) {
        perform("Vereinfachen") { $0.simplify(edges: edges, toleranceMeters: tolerance) }
    }

    func append(fileAt url: URL) {
        do {
            let other = try document.readForAppending(url)
            perform("Datei hinzufügen") { $0.append(other) }
            state.fitRequest += 1
        } catch {
            state.errorMessage = error.localizedDescription
        }
    }

    func gpxData() -> Data? {
        do { return try document.codec.exportGPX(network) } catch {
            state.errorMessage = error.localizedDescription
            return nil
        }
    }
}
