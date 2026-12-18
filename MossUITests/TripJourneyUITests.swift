import XCTest

/// Creating, changing and removing trips and plans in the real app.
final class TripJourneyUITests: MossUITestCase {
    func testATripCanBeCreatedRenamedAndDeletedAndEachChangeSurvivesARelaunch() throws {
        signIn(try fixture.createAccount())
        waitForTrips()
        XCTAssertTrue(app.staticTexts["No trips yet"].waitForExistence(timeout: timeout))

        createTrip(title: "Porto weekend", destination: "Porto")
        relaunch()
        waitForTrips()
        XCTAssertTrue(tripRow("Porto weekend").waitForExistence(timeout: timeout), "The new trip was lost on relaunch")

        openTrip("Porto weekend")
        tripMenu("Edit trip").tap()
        XCTAssertTrue(app.navigationBars["Edit trip"].waitForExistence(timeout: timeout))
        replaceText(in: app.textFields["Title"], with: "Porto and Douro")
        app.navigationBars["Edit trip"].buttons["Save"].tap()
        XCTAssertTrue(app.navigationBars["Porto and Douro"].waitForExistence(timeout: timeout))
        capture("Renamed trip")

        relaunch()
        waitForTrips()
        XCTAssertTrue(tripRow("Porto and Douro").waitForExistence(timeout: timeout), "The new title was lost on relaunch")
        XCTAssertFalse(tripRow("Porto weekend").exists)

        openTrip("Porto and Douro")
        tripMenu("Delete trip").tap()
        let confirm = app.alerts["Delete Porto and Douro?"]
        XCTAssertTrue(confirm.waitForExistence(timeout: timeout))
        confirm.buttons["Delete"].tap()
        XCTAssertTrue(app.staticTexts["No trips yet"].waitForExistence(timeout: timeout))

        relaunch()
        waitForTrips()
        XCTAssertTrue(app.staticTexts["No trips yet"].waitForExistence(timeout: timeout), "The deleted trip came back")
    }

    func testATripNeedsATitleAndDestinationAndCancellingSavesNothing() throws {
        signIn(try fixture.createAccount())
        waitForTrips()
        openNewTrip()
        let save = app.navigationBars["New trip"].buttons["Save"]
        XCTAssertFalse(save.isEnabled, "Save is enabled for an empty trip")

        let title = app.textFields["Title"]
        title.tap()
        title.typeText("Only a title")
        XCTAssertFalse(save.isEnabled, "Save is enabled without a destination")

        let destination = app.textFields["Destination"]
        destination.tap()
        destination.typeText("Seville")
        XCTAssertTrue(save.isEnabled, "Save stays disabled for a complete trip")

        app.navigationBars["New trip"].buttons["Cancel"].tap()
        XCTAssertTrue(app.staticTexts["No trips yet"].waitForExistence(timeout: timeout), "Cancelling created a trip")
    }

    func testPlansCanBeAddedRenamedAndRemovedAndTodayShowsThem() throws {
        signIn(try fixture.createAccount())
        waitForTrips()
        // New trips start today, so today's plans also appear on the Today tab.
        createTrip(title: "Lisbon days")
        openTrip("Lisbon days")
        XCTAssertTrue(app.staticTexts["Nothing planned yet"].waitForExistence(timeout: timeout))

        app.navigationBars["Lisbon days"].buttons["Add a plan"].tap()
        XCTAssertTrue(app.navigationBars["Add a plan"].waitForExistence(timeout: timeout))
        let save = app.navigationBars["Add a plan"].buttons["Save"]
        XCTAssertFalse(save.isEnabled, "Save is enabled for a plan without a title")
        let title = app.textFields["Title"]
        title.tap()
        title.typeText("Dinner at Taberna")
        save.tap()
        XCTAssertTrue(app.navigationBars["Add a plan"].waitForNonExistence(timeout: timeout))
        XCTAssertTrue(app.staticTexts["Dinner at Taberna"].waitForExistence(timeout: timeout))

        openTab("Today")
        XCTAssertTrue(app.staticTexts["Dinner at Taberna"].waitForExistence(timeout: timeout), "Today does not show today's plan")
        capture("Today shows the plan")

        relaunch()
        waitForTrips()
        openTab("Today")
        XCTAssertTrue(app.staticTexts["Dinner at Taberna"].waitForExistence(timeout: timeout), "The plan was lost on relaunch")

        openTab("Trips")
        openTrip("Lisbon days")
        app.staticTexts["Dinner at Taberna"].tap()
        XCTAssertTrue(app.navigationBars["Edit plan"].waitForExistence(timeout: timeout))
        replaceText(in: app.textFields["Title"], with: "Dinner at Ramiro")
        app.navigationBars["Edit plan"].buttons["Save"].tap()
        XCTAssertTrue(app.staticTexts["Dinner at Ramiro"].waitForExistence(timeout: timeout))

        app.staticTexts["Dinner at Ramiro"].swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Nothing planned yet"].waitForExistence(timeout: timeout))

        relaunch()
        waitForTrips()
        openTrip("Lisbon days")
        XCTAssertTrue(app.staticTexts["Nothing planned yet"].waitForExistence(timeout: timeout), "The removed plan came back")
    }

    func testAnExpiredSessionAsksToSignInAgainWithoutLosingTrips() throws {
        let account = try fixture.createAccount()
        signIn(account)
        waitForTrips()
        createTrip(title: "Kept trip")

        try fixture.revokeSessions(of: account)
        // Creating a trip checks the allowance with the API, which now refuses
        // the session: the app asks for the same account again, keeping the
        // local database and its queue for when it returns.
        openNewTrip()
        fillTrip(title: "After expiry", destination: "Faro")
        app.navigationBars["New trip"].buttons["Save"].tap()
        let alert = app.alerts.firstMatch
        if alert.waitForExistence(timeout: 5) {
            alert.buttons.firstMatch.tap()
        }
        waitForSignIn()
        capture("Expired session asks to sign in again")

        signIn(account)
        waitForTrips()
        XCTAssertTrue(tripRow("Kept trip").waitForExistence(timeout: timeout), "Local trips were lost when the session expired")
        XCTAssertFalse(tripRow("After expiry").exists, "A trip was created without a valid session")
    }

    // MARK: - Helpers

    /// Edit and Delete live in the trip's overflow menu.
    private func tripMenu(_ action: String) -> XCUIElement {
        let direct = app.buttons[action]
        if direct.exists { return direct }
        app.navigationBars.buttons["More"].firstMatch.tap()
        let item = app.buttons[action].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: timeout), "\(action) is not in the trip menu")
        return item
    }

    private func replaceText(in field: XCUIElement, with text: String) {
        field.tap()
        let current = (field.value as? String) ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 2))
        field.typeText(text)
    }
}
