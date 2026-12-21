import MapKit
import XCTest
@testable import AppUnderTest

final class TransitLineTests: XCTestCase {
    private func plan(mode: TransportMode?, kind: ItineraryItemKind = .transport) -> ItineraryItem {
        ItineraryItem(id: UUID(), tripID: UUID(), ownerID: UUID(), kind: kind,
                      title: "Tube", locationName: "King's Cross", destinationName: "Covent Garden",
                      transportMode: mode, sortOrder: 0)
    }

    private func coordinates(for item: ItineraryItem) -> [String: CLLocationCoordinate2D] {
        ["\(item.id):from": CLLocationCoordinate2D(latitude: 51.5308, longitude: -0.1238),
         "\(item.id):to": CLLocationCoordinate2D(latitude: 51.5129, longitude: -0.1243)]
    }

    func testOnlyLocatedTransitPlansGetALine() {
        let transit = plan(mode: .transit)
        let lines = TransitLine.lines(for: [transit], coordinates: coordinates(for: transit))
        XCTAssertEqual(lines.map(\.id), [transit.id])
        XCTAssertEqual(lines.first?.from.latitude, 51.5308)
        XCTAssertEqual(lines.first?.to.latitude, 51.5129)
        XCTAssertTrue(TransitLine.lines(for: [transit], coordinates: [:]).isEmpty, "Both stops must be found")

        for other in [plan(mode: .walking), plan(mode: .driving), plan(mode: .cycling), plan(mode: nil), plan(mode: .transit, kind: .activity)] {
            XCTAssertTrue(TransitLine.lines(for: [other], coordinates: coordinates(for: other)).isEmpty)
        }
        let walking = plan(mode: .walking)
        XCTAssertEqual(TripMapRouteInput.inputs(for: [walking, transit], coordinates: coordinates(for: walking).merging(coordinates(for: transit)) { $1 }).map(\.id),
                       [walking.id], "Transit still never asks MapKit for route geometry")
    }

    func testDistanceIsMeasuredToTheSegmentNotTheInfiniteLine() {
        let a = CGPoint(x: 0, y: 0), b = CGPoint(x: 100, y: 0)
        XCTAssertEqual(TransitLine.distance(from: CGPoint(x: 50, y: 10), toSegment: a, b), 10, accuracy: 0.001)
        XCTAssertEqual(TransitLine.distance(from: CGPoint(x: 130, y: 40), toSegment: a, b), 50, accuracy: 0.001)
        XCTAssertEqual(TransitLine.distance(from: CGPoint(x: 3, y: 4), toSegment: a, a), 5, accuracy: 0.001)
    }

    func testTapNearTheLineOpensItButTapsOnPinsOrAwayDoNot() {
        let id = UUID()
        let a = CGPoint(x: 0, y: 0), b = CGPoint(x: 200, y: 0)
        let segments = [(id: id, from: a, to: b)]
        XCTAssertEqual(TransitLine.hit(at: CGPoint(x: 100, y: 15), segments: segments, pins: [a, b]), id)
        XCTAssertNil(TransitLine.hit(at: CGPoint(x: 100, y: 40), segments: segments, pins: [a, b]))
        XCTAssertNil(TransitLine.hit(at: CGPoint(x: 8, y: 4), segments: segments, pins: [a, b]), "The stop's pin wins")
        XCTAssertNil(TransitLine.hit(at: CGPoint(x: 100, y: 5), segments: segments, pins: [CGPoint(x: 105, y: 10)]),
                     "Another plan's pin on the line wins")
    }

    func testTapPicksTheNearestOfOverlappingLines() {
        let near = UUID(), far = UUID()
        let segments = [(id: far, from: CGPoint(x: 0, y: 20), to: CGPoint(x: 200, y: 20)),
                        (id: near, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 200, y: 0))]
        XCTAssertEqual(TransitLine.hit(at: CGPoint(x: 100, y: 6), segments: segments, pins: []), near)
        XCTAssertEqual(TransitLine.hit(at: CGPoint(x: 100, y: 16), segments: segments, pins: []), far)
    }
}
