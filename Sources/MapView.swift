import SwiftUI
import MapKit

/// A multipolygon that remembers the colour it should be filled with.
final class ColoredMultiPolygon: MKMultiPolygon {
    var fillUIColor: UIColor = .systemBlue
}
/// Outlined-only multipolygon used for the frontier (unexplored edges).
final class FrontierMultiPolygon: MKMultiPolygon {}

/// Map used two ways:
///   • Live map — follows you, draws explored hexes (coloured by tag), the
///     frontier, media badges, and reports taps on a hex.
///   • Day map  — draws one day's hexes plus the route line, zoomed to fit.
struct MapView: UIViewRepresentable {
    var fills: [HexFill]
    var frontier: Set<Hex> = []
    var mediaHexes: Set<Hex> = []
    var path: [CLLocationCoordinate2D] = []
    var followsUser: Bool = true
    var fitToContent: Bool = false
    var styleVersion: Int = 0
    var onTapHex: ((Hex) -> Void)? = nil

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.pointOfInterestFilter = .excludingAll
        map.showsUserLocation = followsUser
        if followsUser { map.userTrackingMode = .follow }
        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
        map.addGestureRecognizer(tap)
        context.coordinator.mapView = map
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.onTapHex = onTapHex
        context.coordinator.update(map: map, fills: fills, frontier: frontier,
                                   mediaHexes: mediaHexes, path: path,
                                   fitToContent: fitToContent, styleVersion: styleVersion)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, MKMapViewDelegate {
        weak var mapView: MKMapView?
        var onTapHex: ((Hex) -> Void)?
        private var signature = ""
        private var didFit = false

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let map = mapView, let onTapHex else { return }
            let point = gesture.location(in: map)
            let coord = map.convert(point, toCoordinateFrom: map)
            onTapHex(HexGrid.hex(for: coord))
        }

        func update(map: MKMapView, fills: [HexFill], frontier: Set<Hex>,
                    mediaHexes: Set<Hex>, path: [CLLocationCoordinate2D],
                    fitToContent: Bool, styleVersion: Int) {
            let sig = "\(styleVersion)-\(fills.count)-\(frontier.count)-\(mediaHexes.count)-\(path.count)"
            guard sig != signature else { return }
            signature = sig

            map.removeOverlays(map.overlays)
            map.removeAnnotations(map.annotations.filter { !($0 is MKUserLocation) })

            // Explored hexes, grouped by colour into one overlay each.
            let groups = Dictionary(grouping: fills, by: { $0.color })
            for (color, items) in groups {
                let polys = items.map { polygon(for: $0.hex) }
                let overlay = ColoredMultiPolygon(polys)
                overlay.fillUIColor = color
                map.addOverlay(overlay, level: .aboveRoads)
            }

            // Frontier (unexplored edges) — outline only.
            if !frontier.isEmpty {
                let polys = frontier.map { polygon(for: $0) }
                map.addOverlay(FrontierMultiPolygon(polys), level: .aboveRoads)
            }

            // Route line for the day view.
            if path.count > 1 {
                map.addOverlay(MKPolyline(coordinates: path, count: path.count), level: .aboveLabels)
            }

            // Camera badge on hexes that have photos/videos.
            for hex in mediaHexes {
                let center = HexGrid.corners(of: hex)
                let c = centroid(of: center)
                let pin = MediaAnnotation(); pin.coordinate = c
                map.addAnnotation(pin)
            }

            if fitToContent, !path.isEmpty, !didFit {
                didFit = true
                var rect = MKMapRect.null
                for c in path {
                    let p = MKMapPoint(c)
                    rect = rect.union(MKMapRect(x: p.x, y: p.y, width: 0, height: 0))
                }
                map.setVisibleMapRect(rect,
                    edgePadding: UIEdgeInsets(top: 70, left: 40, bottom: 70, right: 40),
                    animated: false)
            }
        }

        private func polygon(for hex: Hex) -> MKPolygon {
            let coords = HexGrid.corners(of: hex)
            return MKPolygon(coordinates: coords, count: coords.count)
        }

        private func centroid(of coords: [CLLocationCoordinate2D]) -> CLLocationCoordinate2D {
            let lat = coords.map(\.latitude).reduce(0, +) / Double(coords.count)
            let lon = coords.map(\.longitude).reduce(0, +) / Double(coords.count)
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }

        // MARK: Renderers

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let colored = overlay as? ColoredMultiPolygon {
                let r = MKMultiPolygonRenderer(multiPolygon: colored)
                r.fillColor = colored.fillUIColor.withAlphaComponent(0.32)
                r.strokeColor = colored.fillUIColor.withAlphaComponent(0.65)
                r.lineWidth = 0.5
                return r
            }
            if let frontierOverlay = overlay as? FrontierMultiPolygon {
                let r = MKMultiPolygonRenderer(multiPolygon: frontierOverlay)
                r.fillColor = UIColor.systemYellow.withAlphaComponent(0.08)
                r.strokeColor = UIColor.systemOrange.withAlphaComponent(0.9)
                r.lineWidth = 1.5
                r.lineDashPattern = [4, 4]
                return r
            }
            if let line = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: line)
                r.strokeColor = .systemOrange
                r.lineWidth = 4
                r.lineJoin = .round; r.lineCap = .round
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard annotation is MediaAnnotation else { return nil }
            let id = "media"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
            view.annotation = annotation
            view.markerTintColor = .systemPurple
            view.glyphImage = UIImage(systemName: "camera.fill")
            view.displayPriority = .defaultLow
            return view
        }
    }
}

final class MediaAnnotation: NSObject, MKAnnotation {
    dynamic var coordinate = CLLocationCoordinate2D()
}
