import XCTest
@testable import AppUnderTest

final class PlanSearchTests: XCTestCase {
    private func plan(
        _ title: String,
        kind: ItineraryItemKind = .activity,
        location: String? = nil,
        destination: String? = nil,
        mode: TransportMode? = nil,
        notes: String? = nil
    ) -> ItineraryItem {
        ItineraryItem(
            id: UUID(),
            tripID: UUID(),
            ownerID: UUID(),
            kind: kind,
            title: title,
            locationName: location,
            destinationName: destination,
            transportMode: mode,
            startsAt: nil,
            endsAt: nil,
            notes: notes,
            sortOrder: 0,
            createdAt: nil,
            updatedAt: nil
        )
    }

    func testABlankQueryKeepsEveryPlan() {
        let plans = [plan("Castle"), plan("Dinner", kind: .food)]
        XCTAssertEqual(PlanSearch.filter(plans, query: ""), plans)
        XCTAssertEqual(PlanSearch.filter(plans, query: "   \n"), plans)
    }

    func testMatchesTitlePlacesNotesKindAndModeIgnoringCaseAndAccents() {
        let castle = plan("Castelo de São Jorge", location: "Alfama")
        let dinner = plan("Dinner", kind: .food, notes: "Booked for eight, ask for the terrace")
        let train = plan("Train", kind: .transport, location: "Lisbon", destination: "Sintra", mode: .transit)
        let plans = [castle, dinner, train]

        XCTAssertEqual(PlanSearch.filter(plans, query: "sao jorge"), [castle])
        XCTAssertEqual(PlanSearch.filter(plans, query: "ALFAMA"), [castle])
        XCTAssertEqual(PlanSearch.filter(plans, query: "terrace"), [dinner])
        XCTAssertEqual(PlanSearch.filter(plans, query: "food"), [dinner])
        XCTAssertEqual(PlanSearch.filter(plans, query: "sintra"), [train])
        XCTAssertEqual(PlanSearch.filter(plans, query: "public transport"), [train])
    }

    func testEveryWordMustMatchButMayComeFromDifferentFields() {
        let dinner = plan("Dinner", kind: .food, location: "Time Out Market")
        let lunch = plan("Lunch", kind: .food, location: "Belém")
        let plans = [dinner, lunch]

        XCTAssertEqual(PlanSearch.filter(plans, query: "food market"), [dinner])
        XCTAssertEqual(PlanSearch.filter(plans, query: "belem lunch"), [lunch])
        XCTAssertEqual(PlanSearch.filter(plans, query: "dinner belem"), [])
    }
}
