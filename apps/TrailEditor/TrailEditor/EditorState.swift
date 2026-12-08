import SwiftUI
import MapKit
import EditorCore

/// What is selected in the editor.
enum Selection: Hashable {
    case route(TrailID)
    case edge(TrailID)
    case vertex(edge: TrailID, index: Int)
    case node(TrailID)

    var edgeID: TrailID? {
        switch self {
        case .edge(let e), .vertex(let e, _): return e
        default: return nil
        }
    }
}

enum MapStyleChoice: String, CaseIterable, Identifiable {
    case standard = "Karte"
    case satellite = "Satellit"
    case hybrid = "Hybrid"

    var id: String { rawValue }

    var mapType: MKMapType {
        switch self {
        case .standard: return .standard
        case .satellite: return .satellite
        case .hybrid: return .hybrid
        }
    }
}

/// Per-window editor state: selection and view settings. The trail itself
/// lives in `TrailDocument`.
final class EditorState: ObservableObject {
    @Published var selection: Selection?
    /// nil: level of detail follows the zoom; otherwise a fixed tolerance in meters.
    @Published var fixedTolerance: Double?
    @Published var hiddenRoutes: Set<TrailID> = []
    @Published var mapStyle: MapStyleChoice = .standard
    @Published var showInspector = true
    @Published var errorMessage: String?
    /// Incremented to zoom the map to the whole trail.
    @Published var fitRequest = 0
    /// Start vertex for "cut out section".
    @Published var cutStart: (edge: TrailID, index: Int)?

    /// Reported by the map.
    @Published var displayedTolerance: Double = 0
    @Published var displayedVertices = 0
    @Published var metersPerPoint: Double = 0

    let lod = LODCache()

    /// Vertex handles are shown and draggable when one screen point is below
    /// this many meters.
    static let handleMetersPerPoint = 12.0

    var handlesVisible: Bool { metersPerPoint > 0 && metersPerPoint < Self.handleMetersPerPoint }
}

/// Colors for routes, chosen to stay apart on the standard map and on satellite imagery.
enum RoutePalette {
    static let colors: [NSColor] = [
        NSColor(srgbRed: 0.85, green: 0.20, blue: 0.15, alpha: 1),
        NSColor(srgbRed: 0.10, green: 0.45, blue: 0.85, alpha: 1),
        NSColor(srgbRed: 0.55, green: 0.25, blue: 0.75, alpha: 1),
        NSColor(srgbRed: 0.05, green: 0.60, blue: 0.45, alpha: 1),
        NSColor(srgbRed: 0.90, green: 0.55, blue: 0.05, alpha: 1),
        NSColor(srgbRed: 0.80, green: 0.25, blue: 0.55, alpha: 1),
    ]
    static let unrouted = NSColor(srgbRed: 0.45, green: 0.45, blue: 0.45, alpha: 1)

    static func color(forRouteAt index: Int) -> NSColor { colors[index % colors.count] }
}

extension TrailNetwork {
    /// Index of the first visible route using an edge, for coloring.
    func colorRouteIndex(of edge: TrailID, hidden: Set<TrailID>) -> Int? {
        routes.firstIndex { !hidden.contains($0.id) && $0.entries.contains { $0.edge == edge } }
    }
}

enum Format {
    static func km(_ meters: Double) -> String {
        meters >= 10_000 ? String(format: "%.1f km", meters / 1000)
            : meters >= 1000 ? String(format: "%.2f km", meters / 1000)
            : String(format: "%.0f m", meters)
    }

    static func meters(_ m: Double) -> String { String(format: "%.0f m", m) }

    static func bytes(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.2f MB", Double(n) / 1_000_000)
            : n >= 1000 ? String(format: "%.1f KB", Double(n) / 1000)
            : "\(n) B"
    }

    static func tolerance(_ t: Double) -> String { t == 0 ? "alle Punkte" : String(format: "%g m", t) }

    static func coord(_ c: Coordinate) -> String {
        var s = String(format: "%.6f, %.6f", c.lat, c.lon)
        if let e = c.ele { s += String(format: " · %.0f m", e) }
        return s
    }
}
