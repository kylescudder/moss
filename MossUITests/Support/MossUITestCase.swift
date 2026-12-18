import XCTest

/// Launches the real Moss app, signed out with no local data, against the local
/// API that `Backend/e2e/ios.ts` started.
@MainActor
class MossUITestCase: XCTestCase {
    var app: XCUIApplication!
    var fixture: E2EFixture!

    /// Generous because the first launch after install builds caches and the
    /// API answers over a real network stack.
    let timeout: TimeInterval = 20

    /// Set by `signIn`, so the next screen change first waits for the
    /// save-password sheet iOS shows after a successful sign-in.
    private var awaitingPasswordPrompt = false

    override func setUp() async throws {
        continueAfterFailure = false
        fixture = try E2EFixture.fromEnvironment()
        try fixture.resetRateLimits()
        app = XCUIApplication()
        app.launchArguments = ["-E2EResetLocalState"]
        app.launch()
    }

    override func tearDown() async throws {
        if let app, (testRun?.totalFailureCount ?? 0) > 0 {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Failure — \(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        app?.terminate()
        // A test that stops the API may end early on a failed assertion, so
        // every test leaves the API running for the next one (a no-op when it is).
        try? fixture?.startAPI()
    }

    // MARK: - Steps

    /// Relaunches the app without resetting, as when the user reopens it.
    func relaunch() {
        app.terminate()
        app.launchArguments = []
        app.launch()
    }

    func signIn(_ account: E2EFixture.Account) {
        signIn(email: account.email, password: account.password)
    }

    func signIn(email: String, password: String) {
        let emailField = app.textFields["Email"]
        XCTAssertTrue(emailField.waitForExistence(timeout: timeout), "The sign-in screen did not appear")
        emailField.tap()
        emailField.typeText(email)
        let passwordField = app.secureTextFields["Password"]
        // Keystrokes can be lost while the keyboard or its password suggestions
        // are still appearing, so check the field is filled (a secure field
        // shows dots, or its placeholder when empty) before signing in.
        for _ in 0..<3 {
            passwordField.tap()
            passwordField.typeText(password)
            let value = passwordField.value as? String ?? ""
            if !value.isEmpty && value != "Password" { break }
        }
        app.buttons["Sign in"].firstMatch.tap()
        awaitingPasswordPrompt = true
    }

    /// iOS offers to save the password after a successful sign-in. The sheet is
    /// drawn by the system, may arrive a few seconds late and swallows the first
    /// tap outside it, so look for it in both the app and SpringBoard.
    @discardableResult
    func dismissSavePasswordPrompt(waiting seconds: TimeInterval = 0) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            for owner in [app!, springboard] {
                let notNow = owner.buttons["Not Now"].firstMatch
                if notNow.exists && notNow.isHittable {
                    notNow.tap()
                    return true
                }
            }
            if seconds > 0 { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
        } while Date() < deadline
        return false
    }

    /// Waits for the signed-in tabs, then shows the Trips tab.
    func waitForTrips(file: StaticString = #filePath, line: UInt = #line) {
        showTab("Trips", file: file, line: line)
    }

    /// Taps a tab until its screen shows, clearing the save-password sheet
    /// whenever it gets in the way.
    func showTab(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(
            tab.waitForExistence(timeout: timeout),
            "The signed-in tabs did not appear",
            file: file,
            line: line
        )
        if awaitingPasswordPrompt {
            awaitingPasswordPrompt = false
            dismissSavePasswordPrompt(waiting: 6)
        }
        let screen = app.navigationBars[name]
        let deadline = Date().addingTimeInterval(timeout)
        while !screen.exists && Date() < deadline {
            dismissSavePasswordPrompt()
            tab.tap()
            _ = screen.waitForExistence(timeout: 2)
        }
        XCTAssertTrue(screen.exists, "The \(name) screen did not appear", file: file, line: line)
    }

    func waitForSignIn(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(
            app.textFields["Email"].waitForExistence(timeout: timeout),
            "The sign-in screen did not appear",
            file: file,
            line: line
        )
    }

    func openNewTrip() {
        app.navigationBars["Trips"].buttons["New trip"].tap()
        XCTAssertTrue(app.navigationBars["New trip"].waitForExistence(timeout: timeout))
    }

    func fillTrip(title: String, destination: String) {
        let titleField = app.textFields["Title"]
        titleField.tap()
        titleField.typeText(title)
        let destinationField = app.textFields["Destination"]
        destinationField.tap()
        destinationField.typeText(destination)
    }

    func createTrip(title: String, destination: String = "Lisbon") {
        openNewTrip()
        fillTrip(title: title, destination: destination)
        app.navigationBars["New trip"].buttons["Save"].tap()
        XCTAssertTrue(
            app.navigationBars["New trip"].waitForNonExistence(timeout: timeout),
            "The new trip sheet did not close after saving"
        )
        XCTAssertTrue(tripRow(title).waitForExistence(timeout: timeout), "\(title) is not listed")
    }

    func tripRow(_ title: String) -> XCUIElement {
        app.collectionViews.staticTexts[title].firstMatch
    }

    func openTrip(_ title: String) {
        tripRow(title).tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: timeout))
    }

    func openTab(_ name: String) {
        showTab(name)
    }

    /// Lists build rows lazily, so swipe until a row below the fold exists.
    @discardableResult
    func scrollTo(
        _ element: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        var swipes = 0
        while !(element.exists && element.isHittable) && swipes < 8 {
            app.collectionViews.firstMatch.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "\(element) is not on this screen", file: file, line: line)
        return element
    }

    func signOut(removingLocalData: Bool = false) {
        openTab("Settings")
        let signOut = scrollTo(app.buttons["Sign out"].firstMatch)
        signOut.tap()
        let choice = removingLocalData ? "Sign out and remove local data" : "Sign out"
        let alert = app.alerts["Sign out of Moss?"]
        XCTAssertTrue(alert.waitForExistence(timeout: timeout))
        alert.buttons[choice].tap()
    }

    /// Opens a link the way the system does, accepting the "Open in Moss?"
    /// confirmation SpringBoard may show.
    func openLink(_ link: String) {
        XCUIDevice.shared.system.open(URL(string: link)!)
        let open = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if open.waitForExistence(timeout: 3) {
            open.tap()
        }
    }

    func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
