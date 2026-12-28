import MapKit
import SwiftUI

/// MapKit gives no public transport geometry, so a transit plan is drawn as a
/// dashed connector between its two stops. Tapping it opens the journey in
/// Apple Maps, which has the services, times and changes.
struct TransitLine: Identifiable {
    let id: UUID
    let from: CLLocationCoordinate2D
    let to: CLLocationCoordinate2D

    static func lines(for items: [ItineraryItem], coordinates: [String: CLLocationCoordinate2D]) -> [Self] {
        items.compactMap { item in
            guard item.kind == .transport, item.transportMode == .transit,
                  let from = coordinates["\(item.id):from"],
                  let to = coordinates["\(item.id):to"] else { return nil }
            return Self(id: item.id, from: from, to: to)
        }
    }

    /// The line a tap at `point` lands on, or nil. A tap close to a pin is left
    /// to the pin, so selecting a stop never opens Apple Maps.
    static func hit(at point: CGPoint, segments: [(id: UUID, from: CGPoint, to: CGPoint)],
                    pins: [CGPoint], tolerance: CGFloat = 22, pinClearance: CGFloat = 26) -> UUID? {
        guard !pins.contains(where: { hypot($0.x - point.x, $0.y - point.y) < pinClearance }) else { return nil }
        return segments
            .map { (id: $0.id, distance: distance(from: point, toSegment: $0.from, $0.to)) }
            .filter { $0.distance <= tolerance }
            .min { $0.distance < $1.distance }?
            .id
    }

    static func distance(from point: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(point.x - a.x, point.y - a.y) }
        let t = min(1, max(0, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lengthSquared))
        return hypot(point.x - (a.x + t * dx), point.y - (a.y + t * dy))
    }

    /// The line a map tap lands on, measured in the map's own coordinate space.
    static func hit(at point: CGPoint, lines: [TransitLine], pins: [CLLocationCoordinate2D], proxy: MapProxy) -> UUID? {
        let segments = lines.compactMap { line -> (id: UUID, from: CGPoint, to: CGPoint)? in
            guard let from = proxy.convert(line.from, to: .local),
                  let to = proxy.convert(line.to, to: .local) else { return nil }
            return (line.id, from, to)
        }
        return hit(at: point, segments: segments, pins: pins.compactMap { proxy.convert($0, to: .local) })
    }
}

/// A transit line: the route colour, dashed, on a dashed casing.
struct TransitLineOverlay: MapContent {
    let line: TransitLine
    let color: Color

    var body: some MapContent {
        MapPolyline(coordinates: [line.from, line.to])
            .stroke(Theme.Colors.mapRouteOutline,
                    style: StrokeStyle(lineWidth: 8, lineCap: .round, dash: [10, 12]))
        MapPolyline(coordinates: [line.from, line.to])
            .stroke(color, style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [10, 12]))
    }
}

enum AppleMapsDirections {
    /// Opens Apple Maps with the plan's stops and travel mode filled in.
    static func open(from source: MKMapItem, to destination: MKMapItem, fromName: String?, toName: String?, mode: TransportMode?) {
        source.name = source.name?.nilIfBlank ?? fromName
        destination.name = destination.name?.nilIfBlank ?? toName
        let directionsMode = mode?.mapsDirectionsMode ?? MKLaunchOptionsDirectionsModeDefault
        MKMapItem.openMaps(with: [source, destination], launchOptions: [MKLaunchOptionsDirectionsModeKey: directionsMode])
    }
}
