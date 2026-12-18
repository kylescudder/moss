import MapKit
import XCTest
@testable import AppUnderTest

@MainActor
final class PlaceMatchingTests: XCTestCase {
    private func place(_ name: String, latitude: Double, longitude: Double) -> MKMapItem {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude)))
        item.name = name
        return item
    }

    func testLeadingNameNeedsTextOnBothSidesOfAComma() {
        XCTAssertEqual(PlaceMatching.leadingName(of: "British Museum, Great Russell Street"), "British Museum")
        XCTAssertEqual(PlaceMatching.leadingName(of: "  Dishoom ,Covent Garden"), "Dishoom")
        XCTAssertNil(PlaceMatching.leadingName(of: "Tower of London"))
        XCTAssertNil(PlaceMatching.leadingName(of: "British Museum,"))
        XCTAssertNil(PlaceMatching.leadingName(of: ", London"))
    }

    func testBracketedTextDoesNotCountAsTheName() {
        XCTAssertEqual(PlaceMatching.score("Great Russell Street (British Museum)", name: "British Museum"), 0)
        XCTAssertEqual(PlaceMatching.score("The British Museum", name: "British Museum"), 1)
        XCTAssertEqual(PlaceMatching.score("Hotel Indigo London - Paddington by IHG", name: "Hotel Indigo"), 1)
        XCTAssertEqual(PlaceMatching.score("Café Rouge", name: "cafe rouge"), 1)
        XCTAssertEqual(PlaceMatching.score("Fortnum & Mason", name: "Fortnum and Mason"), 1)
        XCTAssertEqual(PlaceMatching.score("Kings Cross Station", name: "King’s Cross"), 1)
        XCTAssertEqual(PlaceMatching.score(nil, name: "British Museum"), 0)
    }

    func testNameOnlyMatchReplacesANearbyMismatch() {
        let stand = place("Great Russell Street (British Museum)", latitude: 51.5185, longitude: -0.1265)
        let museum = place("The British Museum", latitude: 51.5194, longitude: -0.1270)
        XCTAssertEqual(PlaceMatching.better(stand, museum, name: "British Museum"), museum)
        XCTAssertEqual(PlaceMatching.better(nil, museum, name: "British Museum"), museum)
        XCTAssertEqual(PlaceMatching.better(stand, nil, name: "British Museum"), stand)
    }

    func testNameOnlyMatchNeverWinsWhenItIsNoBetterOrInAnotherCity() {
        let street = place("Great Russell Street (British Museum)", latitude: 51.5185, longitude: -0.1265)
        let elsewhere = place("British Museum Shop", latitude: 53.4808, longitude: -2.2426)
        XCTAssertEqual(PlaceMatching.better(street, elsewhere, name: "British Museum"), street, "Over 10 km away")
        let first = place("Dishoom Covent Garden", latitude: 51.5124, longitude: -0.1269)
        let other = place("Dishoom Shoreditch", latitude: 51.5245, longitude: -0.0765)
        XCTAssertEqual(PlaceMatching.better(first, other, name: "Dishoom"), first, "An equally good name keeps the full-text match")
    }

    func testLiveNameAndStreetFindsTheMuseumNotATaxiStand() async throws {
        guard ProcessInfo.processInfo.environment["MOSS_LIVE_MAPS"] == "1" else {
            XCTFail("Live Apple Maps test: run it with the MossLiveMaps scheme.")
            return
        }
        let model = TripMapPlaces()
        let item = ItineraryItem(id: UUID(), tripID: UUID(), ownerID: UUID(), kind: .activity, title: "Museum",
                                 locationName: "British Museum, Great Russell Street", sortOrder: 0)
        let places = TripMapPlace.places(for: [item])
        await model.load(places, destination: "London")
        let match = try XCTUnwrap(model.mapItems[places[0].id])
        XCTAssertEqual(PlaceMatching.score(match.name, name: "British Museum"), 1, "Matched \(match.name ?? "nothing")")
        XCTAssertNotEqual(match.pointOfInterestCategory, .publicTransport)
    }
}
