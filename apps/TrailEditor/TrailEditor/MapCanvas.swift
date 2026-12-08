import SwiftUI
import MapKit
import EditorCore

/// The map: draws every edge at the level of detail that fits the zoom,
/// nodes (junctions, ends), and the vertex handles of the selected edge.
/// Click selects, drag moves vertices and nodes, ⌥-click on the selected
/// edge inserts a vertex. Built on MKMapView for control over drawing and
/// hit testing.
struct MapCanvas: NSViewRepresentable {
    var network: TrailNetwork
    var selection: Selection?
    var hiddenRoutes: Set<TrailID>
    var fixedTolerance: Double?
    var fitRequest: Int
    var mapStyle: MapStyleChoice
    var cutStart: (edge: TrailID, index: Int)?
    var lod: LODCache

    var onSelect: (Selection?) -> Void
    var onMoveVertex: (TrailID, Int, Coordinate) -> Void
    var onMoveNode: (TrailID, Coordinate, TrailID?) -> Void
    var onInsertVertex: (TrailID, Int, Coordinate) -> Void
    var onViewport: (_ tolerance: Double, _ vertices: Int, _ metersPerPoint: Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsCompass = true
        map.showsScale = true
        map.showsZoomControls = true
        map.pointOfInterestFilter = .excludingAll
        map.mapType = mapStyle.mapType
        context.coordinator.map = map

        let click = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleClick(_:)))
        click.delegate = context.coordinator
        map.addGestureRecognizer(click)
        let pan = NSPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        map.addGestureRecognizer(pan)
        context.coordinator.pan = pan
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        let c = context.coordinator
        c.parent = self
        if map.mapType != mapStyle.mapType { map.mapType = mapStyle.mapType }
        let key = RenderKey(network: network, selection: selection, hidden: hiddenRoutes,
                            fixed: fixedTolerance, cutEdge: cutStart?.edge, cutIndex: cutStart?.index)
        if c.renderKey != key {
            let firstContent = c.renderKey?.network.isEmpty ?? true
            c.renderKey = key
            if firstContent && !network.isEmpty { c.fit(animated: false) }
            c.rebuild()
        }
        if c.fitRequest != fitRequest {
            c.fitRequest = fitRequest
            c.fit(animated: true)
        }
    }

    struct RenderKey: Equatable {
        var network: TrailNetwork
        var selection: Selection?
        var hidden: Set<TrailID>
        var fixed: Double?
        var cutEdge: TrailID?
        var cutIndex: Int?
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, MKMapViewDelegate, NSGestureRecognizerDelegate {
        var parent: MapCanvas
        weak var map: MKMapView?
        weak var pan: NSPanGestureRecognizer?
        var renderKey: RenderKey?
        var fitRequest = 0
        var tolerance: Double = -1
        /// Displayed (LOD-filtered) geometry per edge, in map points, for hit testing.
        var displayed: [TrailID: [MKMapPoint]] = [:]

        enum DragTarget {
            case vertex(edge: TrailID, index: Int)
            case node(TrailID)
        }
        var drag: DragTarget?
        var dragAnchors: [MKMapPoint] = []
        var preview: MKPolyline?
        var dragMarker: DragMarkerOverlay?

        init(_ parent: MapCanvas) { self.parent = parent }

        var network: TrailNetwork { parent.network }

        // MARK: Scale

        /// Ground meters per screen point at the map's center.
        var metersPerPoint: Double {
            guard let map, map.bounds.width > 0 else { return 0 }
            let rect = map.visibleMapRect
            let mpp = rect.size.width / Double(map.bounds.width)
            return mpp * MKMetersPerMapPointAtLatitude(map.centerCoordinate.latitude)
        }

        var mapPointsPerPoint: Double {
            guard let map, map.bounds.width > 0 else { return 1 }
            return map.visibleMapRect.size.width / Double(map.bounds.width)
        }

        var currentTolerance: Double {
            parent.fixedTolerance ?? DisplayLevels.tolerance(metersPerPoint: metersPerPoint)
        }

        var handlesVisible: Bool {
            let m = metersPerPoint
            return m > 0 && m < EditorState.handleMetersPerPoint
        }

        // MARK: Drawing

        func rebuild() {
            guard let map else { return }
            let tol = currentTolerance
            tolerance = tol
            map.removeOverlays(map.overlays)
            map.removeAnnotations(map.annotations)
            displayed = [:]

            let net = network
            let hidden = parent.hiddenRoutes
            let selectedEdge = parent.selection?.edgeID
            var lines: [EdgeLine] = []
            var selectedLine: EdgeLine?
            var vertexTotal = 0
            for e in net.edges {
                let lod = parent.lod.lod(for: e)
                let idx = lod.indices(tolerance: tol)
                vertexTotal += idx.count
                var coords = idx.map { CLLocationCoordinate2D(latitude: e.points[$0].lat, longitude: e.points[$0].lon) }
                displayed[e.id] = coords.map { MKMapPoint($0) }
                let line = EdgeLine(coordinates: &coords, count: coords.count)
                line.edgeID = e.id
                let routeIndex = net.colorRouteIndex(of: e.id, hidden: hidden)
                line.color = routeIndex.map(RoutePalette.color(forRouteAt:)) ?? RoutePalette.unrouted
                line.dashed = routeIndex.map { net.routes[$0].alternateOf != nil } ?? false
                line.faint = routeIndex == nil && !net.routes(using: e.id).isEmpty
                line.selected = e.id == selectedEdge
                if line.selected { selectedLine = line } else { lines.append(line) }
            }
            if case .route(let rid) = parent.selection, let r = net.route(rid) {
                let ids = Set(r.entries.map(\.edge))
                for l in lines where ids.contains(l.edgeID) { l.highlighted = true }
            }
            map.addOverlays(lines, level: .aboveRoads)
            if let s = selectedLine { map.addOverlay(s, level: .aboveRoads) }

            // vertex handles of the selected edge
            if let eid = selectedEdge, handlesVisible, let e = net.edge(eid) {
                let h = HandlesOverlay(points: e.points.map { MKMapPoint(CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)) })
                if case .vertex(_, let i) = parent.selection { h.selected = i }
                if let cut = parent.cutStart, cut.edge == eid { h.marked = cut.index }
                map.addOverlay(h, level: .aboveLabels)
            }

            // nodes
            if net.nodes.count <= 5000 {
                let selectedNode: TrailID? = { if case .node(let n) = parent.selection { return n }; return nil }()
                var anns: [NodeAnnotation] = []
                for n in net.nodes {
                    let deg = net.degree(of: n.id)
                    let a = NodeAnnotation(id: n.id, coordinate: CLLocationCoordinate2D(latitude: n.coord.lat, longitude: n.coord.lon))
                    a.kind = deg >= 3 ? .junction : deg == 1 ? .end : .connector
                    a.selected = n.id == selectedNode
                    anns.append(a)
                }
                map.addAnnotations(anns)
            }

            let mpp = metersPerPoint
            DispatchQueue.main.async { self.parent.onViewport(tol, vertexTotal, mpp) }
        }

        func fit(animated: Bool) {
            guard let map, let b = network.bounds else { return }
            let p1 = MKMapPoint(CLLocationCoordinate2D(latitude: b.minLat, longitude: b.minLon))
            let p2 = MKMapPoint(CLLocationCoordinate2D(latitude: b.maxLat, longitude: b.maxLon))
            var rect = MKMapRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y), width: abs(p1.x - p2.x), height: abs(p1.y - p2.y))
            if rect.size.width < 2000 { rect = rect.insetBy(dx: -1000, dy: -1000) }
            map.setVisibleMapRect(rect, edgePadding: NSEdgeInsets(top: 40, left: 40, bottom: 40, right: 40), animated: animated)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let line = overlay as? EdgeLine {
                let r = MKPolylineRenderer(polyline: line)
                r.lineCap = .round
                r.lineJoin = .round
                if line.selected {
                    r.strokeColor = NSColor.controlAccentColor
                    r.lineWidth = 6
                } else {
                    r.strokeColor = line.faint ? line.color.withAlphaComponent(0.35) : line.color
                    r.lineWidth = line.highlighted ? 6 : 3.5
                }
                if line.dashed && !line.selected { r.lineDashPattern = [8, 6] }
                return r
            }
            if let h = overlay as? HandlesOverlay { return HandlesRenderer(overlay: h) }
            if let m = overlay as? DragMarkerOverlay { return HandlesRenderer(overlay: m) }
            if let p = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: p)
                r.strokeColor = NSColor.systemRed
                r.lineWidth = 2
                r.lineDashPattern = [4, 3]
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let a = annotation as? NodeAnnotation else { return nil }
            let v = (mapView.dequeueReusableAnnotationView(withIdentifier: "node") as? NodeView)
                ?? NodeView(annotation: a, reuseIdentifier: "node")
            v.annotation = a
            v.configure(a)
            return v
        }

        // The annotation-based variant of this callback is iOS only.
        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let annotation = view.annotation else { return }
            if let a = annotation as? NodeAnnotation { parent.onSelect(.node(a.id)) }
            mapView.deselectAnnotation(annotation, animated: false)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            let tol = currentTolerance
            let handlesShown = mapView.overlays.contains { $0 is HandlesOverlay }
            let wantHandles = parent.selection?.edgeID != nil && handlesVisible
            if tol != tolerance || handlesShown != wantHandles {
                rebuild()
            } else {
                let mpp = metersPerPoint
                let t = tolerance
                let n = displayed.values.reduce(0) { $0 + $1.count }
                DispatchQueue.main.async { self.parent.onViewport(t, n, mpp) }
            }
        }

        // MARK: Hit testing

        func mapPoint(_ g: NSGestureRecognizer) -> MKMapPoint? {
            guard let map else { return nil }
            let p = g.location(in: map)
            return MKMapPoint(map.convert(p, toCoordinateFrom: map))
        }

        func coordinate(_ p: MKMapPoint) -> Coordinate {
            let c = p.coordinate
            return Coordinate(lon: c.longitude, lat: c.latitude)
        }

        static func dist(_ a: MKMapPoint, _ b: MKMapPoint) -> Double {
            let dx = a.x - b.x, dy = a.y - b.y
            return (dx * dx + dy * dy).squareRoot()
        }

        static func distToSegment(_ p: MKMapPoint, _ a: MKMapPoint, _ b: MKMapPoint) -> Double {
            let dx = b.x - a.x, dy = b.y - a.y
            let l2 = dx * dx + dy * dy
            let t = l2 == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2))
            return dist(p, MKMapPoint(x: a.x + t * dx, y: a.y + t * dy))
        }

        /// Nearest vertex of the selected edge within `radius` screen points.
        func hitVertex(_ p: MKMapPoint, radius: Double) -> (TrailID, Int)? {
            guard handlesVisible, let eid = parent.selection?.edgeID, let e = network.edge(eid) else { return nil }
            let limit = radius * mapPointsPerPoint
            var best: (Int, Double)?
            for (i, c) in e.points.enumerated() {
                let d = Self.dist(p, MKMapPoint(CLLocationCoordinate2D(latitude: c.lat, longitude: c.lon)))
                if d <= limit && d < (best?.1 ?? .infinity) { best = (i, d) }
            }
            return best.map { (eid, $0.0) }
        }

        func hitNode(_ p: MKMapPoint, radius: Double, excluding: TrailID? = nil) -> TrailID? {
            let limit = radius * mapPointsPerPoint
            var best: (TrailID, Double)?
            for n in network.nodes where n.id != excluding {
                let d = Self.dist(p, MKMapPoint(CLLocationCoordinate2D(latitude: n.coord.lat, longitude: n.coord.lon)))
                if d <= limit && d < (best?.1 ?? .infinity) { best = (n.id, d) }
            }
            return best?.0
        }

        func hitEdge(_ p: MKMapPoint, radius: Double) -> TrailID? {
            let limit = radius * mapPointsPerPoint
            var best: (TrailID, Double)?
            for (id, pts) in displayed where pts.count > 1 {
                for i in 1..<pts.count {
                    let a = pts[i - 1], b = pts[i]
                    if p.x < min(a.x, b.x) - limit || p.x > max(a.x, b.x) + limit ||
                        p.y < min(a.y, b.y) - limit || p.y > max(a.y, b.y) + limit { continue }
                    let d = Self.distToSegment(p, a, b)
                    if d <= limit && d < (best?.1 ?? .infinity) { best = (id, d) }
                }
            }
            return best?.0
        }

        // MARK: Click

        @objc func handleClick(_ g: NSClickGestureRecognizer) {
            guard g.state == .ended, let p = mapPoint(g) else { return }
            let option = NSEvent.modifierFlags.contains(.option)
            if option, let eid = parent.selection?.edgeID, network.edge(eid) != nil {
                let c = coordinate(p)
                if let seg = network.nearestSegment(edge: eid, to: c),
                   seg.meters <= 10 * max(metersPerPoint, 0.5) {
                    parent.onInsertVertex(eid, seg.index, c)
                    return
                }
            }
            if let hit = hitVertex(p, radius: 7) {
                parent.onSelect(.vertex(edge: hit.0, index: hit.1))
            } else if let n = hitNode(p, radius: 8) {
                parent.onSelect(.node(n))
            } else if let e = hitEdge(p, radius: 8) {
                parent.onSelect(.edge(e))
            } else {
                parent.onSelect(nil)
            }
        }

        // MARK: Drag

        func gestureRecognizerShouldBegin(_ g: NSGestureRecognizer) -> Bool {
            guard g === pan, let p = mapPoint(g) else { return true }
            if let hit = hitVertex(p, radius: 10), let e = network.edge(hit.0) {
                let (eid, i) = hit
                if i == 0 || i == e.points.count - 1 {
                    drag = .node(i == 0 ? e.start : e.end)
                } else {
                    drag = .vertex(edge: eid, index: i)
                }
            } else if case .node(let n) = parent.selection, hitNode(p, radius: 10) == n {
                drag = .node(n)
            } else {
                drag = nil
                return false
            }
            map?.isScrollEnabled = false
            dragAnchors = anchors()
            return true
        }

        func gestureRecognizer(_ g: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool {
            false
        }

        /// Neighbor vertices of the dragged point, for the rubber-band preview.
        func anchors() -> [MKMapPoint] {
            func mp(_ c: Coordinate) -> MKMapPoint { MKMapPoint(CLLocationCoordinate2D(latitude: c.lat, longitude: c.lon)) }
            switch drag {
            case .vertex(let eid, let i):
                guard let e = network.edge(eid) else { return [] }
                return [mp(e.points[i - 1]), mp(e.points[i + 1])]
            case .node(let n):
                return network.edges.flatMap { e -> [MKMapPoint] in
                    var out: [MKMapPoint] = []
                    if e.start == n, e.points.count > 1 { out.append(mp(e.points[1])) }
                    if e.end == n, e.points.count > 1 { out.append(mp(e.points[e.points.count - 2])) }
                    return out
                }
            case nil:
                return []
            }
        }

        @objc func handlePan(_ g: NSPanGestureRecognizer) {
            guard let map, let p = mapPoint(g) else { return }
            switch g.state {
            case .began, .changed:
                if let old = preview { map.removeOverlay(old) }
                if let old = dragMarker { map.removeOverlay(old) }
                var segs: [MKMapPoint] = []
                for a in dragAnchors { segs += [a, p, a] }
                if segs.isEmpty { segs = [p, p] }
                let line = MKPolyline(points: segs, count: segs.count)
                preview = line
                map.addOverlay(line, level: .aboveLabels)
                let marker = DragMarkerOverlay(points: [p])
                marker.selected = 0
                dragMarker = marker
                map.addOverlay(marker, level: .aboveLabels)
            case .ended:
                finishDrag(at: p, commit: true)
            default:
                finishDrag(at: p, commit: false)
            }
        }

        func finishDrag(at p: MKMapPoint, commit: Bool) {
            if let old = preview { map?.removeOverlay(old) }
            if let old = dragMarker { map?.removeOverlay(old) }
            preview = nil
            dragMarker = nil
            map?.isScrollEnabled = true
            defer { drag = nil }
            guard commit, let target = drag else { return }
            let c = coordinate(p)
            switch target {
            case .vertex(let eid, let i):
                parent.onMoveVertex(eid, i, c)
            case .node(let n):
                parent.onMoveNode(n, c, hitNode(p, radius: 8, excluding: n))
            }
        }
    }
}

// MARK: - Overlays and annotations

final class EdgeLine: MKPolyline {
    var edgeID: TrailID = 0
    var color: NSColor = .gray
    var dashed = false
    var faint = false
    var selected = false
    var highlighted = false
}

/// Round vertex handles of constant screen size.
class HandlesOverlay: NSObject, MKOverlay {
    let points: [MKMapPoint]
    var selected: Int?
    var marked: Int?
    let boundingMapRect: MKMapRect
    var coordinate: CLLocationCoordinate2D { MKMapPoint(x: boundingMapRect.midX, y: boundingMapRect.midY).coordinate }

    init(points: [MKMapPoint]) {
        self.points = points
        var r = MKMapRect.null
        for p in points { r = r.union(MKMapRect(origin: p, size: MKMapSize(width: 0, height: 0))) }
        boundingMapRect = r.insetBy(dx: -2000, dy: -2000)
    }
}

final class DragMarkerOverlay: HandlesOverlay {}

final class HandlesRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let h = overlay as? HandlesOverlay else { return }
        let radius = 4.5 / Double(zoomScale)
        let line = 1.5 / Double(zoomScale)
        let area = mapRect.insetBy(dx: -radius * 3, dy: -radius * 3)
        for (i, p) in h.points.enumerated() where area.contains(p) {
            let special = i == h.selected || i == h.marked
            let r = special ? radius * 1.5 : radius
            let c = point(for: p)
            let rect = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
            context.setFillColor(i == h.selected ? NSColor.systemRed.cgColor
                                 : i == h.marked ? NSColor.systemOrange.cgColor : NSColor.white.cgColor)
            context.setStrokeColor(NSColor.black.withAlphaComponent(0.75).cgColor)
            context.setLineWidth(line)
            context.fillEllipse(in: rect)
            context.strokeEllipse(in: rect)
        }
    }
}

final class NodeAnnotation: NSObject, MKAnnotation {
    enum Kind { case junction, end, connector }
    let id: TrailID
    let coordinate: CLLocationCoordinate2D
    var kind: Kind = .connector
    var selected = false

    init(id: TrailID, coordinate: CLLocationCoordinate2D) {
        self.id = id
        self.coordinate = coordinate
    }
}

/// Nodes: junctions (three or more edges) large and orange, trail ends dark,
/// points where two edges meet small and white.
final class NodeView: MKAnnotationView {
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        wantsLayer = true
        canShowCallout = false
        displayPriority = .required
        collisionMode = .circle
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ a: NodeAnnotation) {
        let size: CGFloat
        let fill: NSColor
        switch a.kind {
        case .junction: size = 14; fill = .systemOrange
        case .end: size = 12; fill = NSColor(white: 0.15, alpha: 1)
        case .connector: size = 9; fill = .white
        }
        let s = a.selected ? size + 6 : size
        frame = CGRect(x: 0, y: 0, width: s, height: s)
        layer?.cornerRadius = s / 2
        layer?.backgroundColor = fill.cgColor
        layer?.borderColor = (a.selected ? NSColor.systemRed : NSColor.black.withAlphaComponent(0.7)).cgColor
        layer?.borderWidth = a.selected ? 3 : 1.5
        toolTip = a.kind == .junction ? "Abzweigung" : a.kind == .end ? "Endpunkt" : "Knoten"
    }
}
