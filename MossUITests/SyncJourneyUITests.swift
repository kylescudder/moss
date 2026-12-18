import XCTest

/// Journeys through the server: uploads, offline queues and the free trip
/// allowance, checked against what PostgreSQL holds.
final class SyncJourneyUITests: MossUITestCase {

    func testATripReachesTheServerAndComesBackAfterSigningInAgain() throws {
        let account = try fixture.createAccount()
        signIn(account)
        waitForTrips()
        createTrip(title: "Synced trip")
        try waitForServer(account) { trips in trips.contains { $0.title == "Synced trip" } }

        signOut(removingLocalData: true)
        waitForSignIn()
        signIn(account)
        waitForTrips()
        XCTAssertTrue(tripRow("Synced trip").waitForExistence(timeout: timeout), "The trip did not sync back down")
    }

    func testATripSavedWhileTheAPIIsDownUploadsWhenItReturns() throws {
        let account = try fixture.createAccount()
        signIn(account)
        waitForTrips()
        // Offline creation needs the synced allowance snapshot, which arrives
        // with the first round trip through PowerSync.
        createTrip(title: "Made online")
        try waitForServer(account, timeout: 60) { trips in trips.contains { $0.title == "Made online" } }

        try fixture.stopAPI()
        createTrip(title: "Queued offline")
        relaunch()
        waitForTrips()
        XCTAssertTrue(tripRow("Queued offline").waitForExistence(timeout: timeout), "The offline trip was lost on relaunch")
        try fixture.startAPI()
        try waitForServer(account, timeout: 90) { trips in trips.contains { $0.title == "Queued offline" } }
    }

    func testAThirdFreeTripShowsThePaywallAndDeletingATripDoesNotRestoreIt() throws {
        let account = try fixture.createAccount()
        signIn(account)
        waitForTrips()
        createTrip(title: "First trip")
        createTrip(title: "Second trip")
        try waitForServer(account) { $0.count == 2 }

        openNewTrip()
        fillTrip(title: "Third trip", destination: "Madrid")
        app.navigationBars["New trip"].buttons["Save"].tap()
        XCTAssertTrue(app.staticTexts["Keep planning trips"].waitForExistence(timeout: timeout), "The paywall did not appear")
        capture("Paywall at the free limit")
        dismissPaywallAndEditor()
        XCTAssertFalse(tripRow("Third trip").exists)

        openTrip("First trip")
        app.navigationBars.buttons["More"].firstMatch.tap()
        app.buttons["Delete trip"].firstMatch.tap()
        app.alerts["Delete First trip?"].buttons["Delete"].tap()
        try waitForServer(account) { trips in trips.contains { $0.title == "First trip" && $0.deleted } }

        openNewTrip()
        fillTrip(title: "Third trip", destination: "Madrid")
        app.navigationBars["New trip"].buttons["Save"].tap()
        XCTAssertTrue(app.staticTexts["Keep planning trips"].waitForExistence(timeout: timeout), "Deleting a trip restored the allowance")
        dismissPaywallAndEditor()
        XCTAssertEqual(try fixture.trips(of: account).count, 2)
    }

    // MARK: - Helpers

    private func waitForServer(
        _ account: E2EFixture.Account,
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line,
        until accept: ([E2EFixture.ServerTrip]) -> Bool
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        var trips: [E2EFixture.ServerTrip] = []
        while Date() < deadline {
            trips = try fixture.trips(of: account)
            if accept(trips) { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        XCTFail("The server never reached the expected trips: \(trips.map(\.title))", file: file, line: line)
    }

    private func dismissPaywallAndEditor() {
        app.swipeDown(velocity: .fast)
        if app.navigationBars["New trip"].waitForExistence(timeout: 5) {
            app.navigationBars["New trip"].buttons["Cancel"].tap()
        }
        waitForTrips()
    }
}
