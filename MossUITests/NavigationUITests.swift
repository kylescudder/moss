import XCTest

/// Tabs and the shortcut links widgets, Siri and the home screen use.
final class NavigationUITests: MossUITestCase {
    func testTheTabsSwitchBetweenTodayTripsAndSettings() throws {
        signIn(try fixture.createAccount())
        waitForTrips()
        openTab("Today")
        XCTAssertTrue(app.navigationBars["Today"].waitForExistence(timeout: timeout))
        openTab("Settings")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: timeout))
        openTab("Trips")
        XCTAssertTrue(app.navigationBars["Trips"].waitForExistence(timeout: timeout))
    }

    func testANewTripLinkOpenedWhileSignedOutOpensTheEditorAfterSignIn() throws {
        let account = try fixture.createAccount()
        waitForSignIn()
        openLink("moss://shortcut/newTrip")
        waitForSignIn()
        XCTAssertFalse(app.navigationBars["New trip"].exists, "The editor opened before sign-in")

        signIn(account)
        XCTAssertTrue(app.navigationBars["New trip"].waitForExistence(timeout: timeout), "The queued shortcut was not delivered after sign-in")
        dismissSavePasswordPrompt(waiting: 6)
        app.navigationBars["New trip"].buttons["Cancel"].tap()
        waitForTrips()
    }

    func testTheTodayLinkSwitchesToToday() throws {
        signIn(try fixture.createAccount())
        waitForTrips()
        openLink("moss://shortcut/today")
        XCTAssertTrue(app.navigationBars["Today"].waitForExistence(timeout: timeout))
    }
}
