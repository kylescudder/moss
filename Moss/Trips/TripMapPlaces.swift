import MapKit
import SwiftUI

/// Endpoints have separate pins, but visit progress belongs to the plan.
struct TripMapPlace: Identifiable, Equatable, Sendable {
    let id: String
    let itemID: UUID
    let location: String

    static func places(for items: [ItineraryItem]) -> [Self] {
        items.flatMap { item in
            var places: [Self] = []
            if let location = item.locationName?.nilIfBlank {
                places.append(Self(id: "\(item.id):from", itemID: item.id, location: location))
            }
            if item.kind == .transport, let destination = item.destinationName?.nilIfBlank,
               destination != item.locationName?.nilIfBlank {
                places.append(Self(id: "\(item.id):to", itemID: item.id, location: destination))
            }
            return places
        }
    }
}

@MainActor
final class TripMapPlaces: ObservableObject {
    @Published private(set) var coordinates: [String: CLLocationCoordinate2D] = [:]
    @Published private(set) var unavailable: Set<String> = []
    /// The matched Apple Maps place, so a plan can show its address and open it in Maps.
    @Published private(set) var mapItems: [String: MKMapItem] = [:]
    @Published private(set) var isLoading = false
    private var generation = UUID()
    private var cache: [String: CLLocationCoordinate2D] = [:]
    private var mapItemCache: [String: MKMapItem] = [:]
    private var regions: [String: MKCoordinateRegion] = [:]

    typealias Resolver = @MainActor (String, String) async throws -> CLLocationCoordinate2D?

    private func resolve(_ location: String, destination: String) async throws -> MKMapItem? {
        // Bias short place names toward the trip, without altering full addresses.
        var region = regions[destination]
        if region == nil {
            let regionRequest = MKLocalSearch.Request()
            regionRequest.naturalLanguageQuery = destination
            if let regionResponse = try? await MKLocalSearch(request: regionRequest).start() {
                regions[destination] = regionResponse.boundingRegion
                region = regionResponse.boundingRegion
            }
        }
        let first = try await search(location, region: region)
        // "Name, street" can match something on that street that only mentions the
        // name, such as a taxi stand, so check the name on its own as well.
        guard let name = PlaceMatching.leadingName(of: location),
              PlaceMatching.score(first?.name, name: name) < 1 else { return first }
        let named = try? await search(name, region: region)
        return PlaceMatching.better(first, named, name: name)
    }

    private func search(_ query: String, region: MKCoordinateRegion?) async throws -> MKMapItem? {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let region { request.region = region }
        try Task.checkCancellation()
        let response = try await MKLocalSearch(request: request).start()
        try Task.checkCancellation()
        return response.mapItems.first
    }

    func load(_ places: [TripMapPlace], destination: String, resolver: Resolver? = nil) async {
        let token = UUID()
        generation = token
        coordinates = [:]
        mapItems = [:]
        unavailable = []
        isLoading = !places.isEmpty
        defer { if generation == token { isLoading = false } }
        for place in places {
            guard !Task.isCancelled, generation == token else { return }
            let key = "\(destination)\n\(place.location)"
            if let cached = cache[key] {
                coordinates[place.id] = cached
                mapItems[place.id] = mapItemCache[key]
                continue
            }
            do {
                let coordinate: CLLocationCoordinate2D?
                var mapItem: MKMapItem?
                if let resolver {
                    coordinate = try await resolver(place.location, destination)
                } else {
                    mapItem = try await resolve(place.location, destination: destination)
                    coordinate = mapItem?.placemark.coordinate
                }
                guard !Task.isCancelled, generation == token else { return }
                if let coordinate, CLLocationCoordinate2DIsValid(coordinate) {
                    cache[key] = coordinate
                    coordinates[place.id] = coordinate
                    if let mapItem {
                        mapItemCache[key] = mapItem
                        mapItems[place.id] = mapItem
                    }
                } else {
                    unavailable.insert(place.id)
                }
            } catch {
                guard !Task.isCancelled, generation == token else { return }
                unavailable.insert(place.id)
                Log.error(error, category: "trip-map.search")
            }
        }
    }
}

/// Chooses between Apple Maps results by how well their names match the place
/// name someone typed.
enum PlaceMatching {
    /// The furthest a name-only match may be from the full text's match.
    static let maxNameOnlyDistance: CLLocationDistance = 10_000

    /// The text before the first comma, when there is more after it.
    static func leadingName(of location: String) -> String? {
        guard let comma = location.firstIndex(of: ",") else { return nil }
        let name = location[..<comma].trimmingCharacters(in: .whitespacesAndNewlines)
        let rest = location[location.index(after: comma)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !rest.isEmpty else { return nil }
        return name
    }

    /// The share of the name's words found in the result's own name. Bracketed
    /// text is ignored, so "Great Russell Street (British Museum)" doesn't count
    /// as the British Museum.
    static func score(_ candidate: String?, name: String) -> Double {
        let wanted = words(name)
        guard let candidate, !wanted.isEmpty else { return 0 }
        let found = Set(words(candidate.replacingOccurrences(of: #"\([^)]*\)"#, with: " ", options: .regularExpression)))
        return Double(wanted.filter(found.contains).count) / Double(wanted.count)
    }

    static func better(_ first: MKMapItem?, _ named: MKMapItem?, name: String) -> MKMapItem? {
        guard let named, score(named.name, name: name) > score(first?.name, name: name) else { return first }
        if let first {
            let from = first.placemark.coordinate
            let to = named.placemark.coordinate
            let distance = CLLocation(latitude: from.latitude, longitude: from.longitude)
                .distance(from: CLLocation(latitude: to.latitude, longitude: to.longitude))
            guard distance <= maxNameOnlyDistance else { return first }
        }
        return named
    }

    private static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && $0 != "the" }
    }
}
