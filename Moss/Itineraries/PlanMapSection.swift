import MapKit
import SwiftUI

/// One plan's places on a map, with the Apple Maps match for each so people can
/// check exactly where it is. Transport plans show both endpoints and, for
/// walking, driving and cycling, the route between them.
struct PlanMapSection: View {
    let item: ItineraryItem
    /// The trip's destination, which biases short place names toward the trip.
    let tripDestination: String
    /// Waits for typing to pause before searching; the editor sets it.
    var debounce: Duration = .zero
    @AppStorage(MapRouteColor.storageKey) private var routeColor: MapRouteColor = .yellow
    @StateObject private var locations = TripMapPlaces()
    @StateObject private var routes = TripMapRoutes()
    @State private var position: MapCameraPosition = .automatic
    @State private var retry = 0
    @State private var routeRetry = 0
    @State private var hasSearched = false
    @State private var detailItem: MKMapItem?

    private var places: [TripMapPlace] { TripMapPlace.places(for: [item]) }
    private var routeInputs: [TripMapRouteInput] {
        guard !locations.isLoading else { return [] }
        return TripMapRouteInput.inputs(for: [item], coordinates: locations.coordinates)
    }
    private var isTransport: Bool { item.kind == .transport }

    var body: some View {
        if !places.isEmpty {
            Section("Map") {
                map
                ForEach(places) { place in placeRow(place) }
                if isTransport { routeRows }
                if !locations.unavailable.isEmpty {
                    Button("Retry place search", systemImage: "arrow.clockwise") { retry += 1 }
                        .disabled(locations.isLoading)
                }
            }
        }
    }

    private var map: some View {
        mapView
            .task(id: SearchKey(places: places, destination: tripDestination, retry: retry)) {
                if hasSearched, debounce > .zero {
                    try? await Task.sleep(for: debounce)
                    guard !Task.isCancelled else { return }
                }
                hasSearched = true
                await locations.load(places, destination: tripDestination)
                position = Self.camera(for: Array(locations.coordinates.values))
            }
            .task(id: RouteKey(inputs: routeInputs, retry: routeRetry)) {
                await routes.load(routeInputs)
            }
            .modifier(PlaceDetailSheet(item: $detailItem))
    }

    private var mapView: some View {
        Map(position: $position) {
            ForEach(routeInputs) { input in
                if let polyline = routes.polylines[input.id] {
                    MapPolyline(polyline)
                        .stroke(Theme.Colors.mapRouteOutline,
                                style: StrokeStyle(lineWidth: 8, lineCap: .round, lineJoin: .round))
                    MapPolyline(polyline)
                        .stroke(routeColor.color,
                                style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                }
            }
            ForEach(places) { place in
                if let coordinate = locations.coordinates[place.id] {
                    Marker(markerTitle(for: place), systemImage: symbol(for: place), coordinate: coordinate)
                        .tint(Theme.Colors.accent)
                }
            }
        }
        .mapControls { MapCompass(); MapScaleView() }
        .frame(height: 240)
        .overlay {
            if locations.isLoading, locations.coordinates.isEmpty {
                ProgressView("Finding on Apple Maps…")
                    .padding(Theme.Spacing.md)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
            }
        }
        .listRowInsets(EdgeInsets())
        .accessibilityLabel("Map of \(item.title)")
    }

    private func placeRow(_ place: TripMapPlace) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            if isTransport {
                Text(isDestination(place) ? "To" : "From")
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            if let mapItem = locations.mapItems[place.id] {
                Text(mapItem.name?.nilIfBlank ?? place.location)
                    .font(.headline)
                if let address = Self.address(of: mapItem), address != mapItem.name {
                    Text(address)
                        .font(.subheadline)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .textSelection(.enabled)
                }
                HStack(spacing: Theme.Spacing.lg) {
                    if #available(iOS 18, *) {
                        Button("Details", systemImage: "info.circle") { detailItem = mapItem }
                    }
                    Button("Open in Maps", systemImage: "map") { mapItem.openInMaps() }
                }
                .font(.subheadline)
                .padding(.top, Theme.Spacing.xs)
            } else if locations.unavailable.contains(place.id) {
                Text(place.location)
                    .font(.headline)
                Label("Apple Maps couldn't find this place. Check its text or try again when online.",
                      systemImage: "mappin.slash")
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
            } else {
                Text(place.location)
                    .font(.headline)
                if locations.isLoading {
                    Text("Finding on Apple Maps…")
                        .font(.caption)
                        .foregroundStyle(Theme.Colors.textSecondary)
                }
            }
        }
        .buttonStyle(.borderless)
        .padding(.vertical, Theme.Spacing.xs)
    }

    @ViewBuilder
    private var routeRows: some View {
        let from = locations.coordinates["\(item.id):from"]
        let to = locations.coordinates["\(item.id):to"]
        if let from, let to {
            if let mode = item.transportMode {
                if !mode.supportsMapRoute {
                    Text("Transit routes aren't drawn here. Open the route in Apple Maps for journeys and times.")
                        .font(.caption)
                        .foregroundStyle(Theme.Colors.textSecondary)
                } else if routes.isLoading {
                    ProgressView("Finding the route…")
                } else if routes.unavailable.contains(item.id) {
                    Label("Route unavailable for \(mode.label.lowercased())", systemImage: "exclamationmark.circle")
                        .font(.caption)
                    Button("Retry route", systemImage: "arrow.clockwise") { routeRetry += 1 }
                        .buttonStyle(.borderless)
                }
            }
            Button("Open route in Apple Maps", systemImage: "arrow.triangle.turn.up.right.diamond") {
                openRoute(from: from, to: to)
            }
            .buttonStyle(.borderless)
        }
    }

    private func openRoute(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) {
        let source = locations.mapItems["\(item.id):from"] ?? MKMapItem(placemark: MKPlacemark(coordinate: from))
        let destination = locations.mapItems["\(item.id):to"] ?? MKMapItem(placemark: MKPlacemark(coordinate: to))
        source.name = source.name?.nilIfBlank ?? item.locationName
        destination.name = destination.name?.nilIfBlank ?? item.destinationName
        let mode = item.transportMode?.mapsDirectionsMode ?? MKLaunchOptionsDirectionsModeDefault
        MKMapItem.openMaps(with: [source, destination], launchOptions: [MKLaunchOptionsDirectionsModeKey: mode])
    }

    private func isDestination(_ place: TripMapPlace) -> Bool { place.id == "\(item.id):to" }

    private func markerTitle(for place: TripMapPlace) -> String {
        locations.mapItems[place.id]?.name?.nilIfBlank ?? place.location
    }

    private func symbol(for place: TripMapPlace) -> String {
        guard isTransport else { return item.kind.symbol }
        return isDestination(place) ? "flag.checkered" : "circle.fill"
    }

    /// Automatic framing zooms a lone pin to street level, so one place gets a
    /// neighbourhood view; several places are framed together.
    static func camera(for coordinates: [CLLocationCoordinate2D]) -> MapCameraPosition {
        guard coordinates.count == 1, let coordinate = coordinates.first else { return .automatic }
        return .camera(MapCamera(centerCoordinate: coordinate, distance: 2500))
    }

    static func address(of mapItem: MKMapItem) -> String? {
        if #available(iOS 26, *) {
            return mapItem.address?.fullAddress.nilIfBlank
        }
        return mapItem.placemark.title?.nilIfBlank
    }

    private struct SearchKey: Equatable {
        let places: [TripMapPlace]
        let destination: String
        let retry: Int
    }

    private struct RouteKey: Equatable {
        let inputs: [TripMapRouteInput]
        let retry: Int
    }
}

/// Apple Maps' own place card (hours, phone, website) where iOS provides it.
private struct PlaceDetailSheet: ViewModifier {
    @Binding var item: MKMapItem?

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.mapItemDetailSheet(item: $item)
        } else {
            content
        }
    }
}
