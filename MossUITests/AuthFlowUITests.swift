import XCTest

/// Signing in and out of the real app against the local API.
final class AuthFlowUITests: MossUITestCase {
    func testSigningInShowsTripsAndSurvivesARelaunch() throws {
        let account = try fixture.createAccount()
        signIn(account)
        waitForTrips()
        XCTAssertTrue(app.staticTexts["No trips yet"].waitForExistence(timeout: timeout))
        capture("Signed in with no trips")

        relaunch()
        waitForTrips()
        XCTAssertFalse(app.textFields["Email"].exists, "A relaunch asked to sign in again")
    }

    func testAWrongPasswordIsRefusedAndNothingIsRemembered() throws {
        let account = try fixture.createAccount()
        signIn(email: account.email, password: "not-the-password")
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'password'")).firstMatch
                .waitForExistence(timeout: timeout),
            "No error explained the refused password"
        )
        XCTAssertFalse(app.tabBars.buttons["Trips"].exists)
        capture("Wrong password refused")

        relaunch()
        waitForSignIn()
    }

    func testAnUnverifiedAccountCannotSignIn() throws {
        let account = try fixture.createAccount(verified: false)
        signIn(account)
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'verif' OR label CONTAINS[c] 'confirm'")).firstMatch
                .waitForExistence(timeout: timeout),
            "No message asked the user to confirm their email"
        )
        XCTAssertFalse(app.tabBars.buttons["Trips"].exists)
        relaunch()
        waitForSignIn()
    }

    func testSigningOutReturnsToSignInAndStaysSignedOut() throws {
        let account = try fixture.createAccount()
        signIn(account)
        waitForTrips()
        signOut()
        waitForSignIn()

        relaunch()
        waitForSignIn()
    }

    func testSignInWhileTheAPIIsDownFailsThenSucceedsOnRetry() throws {
        let account = try fixture.createAccount()
        try fixture.stopAPI()
        signIn(account)
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'connect' OR label CONTAINS[c] 'network' OR label CONTAINS[c] 'server' OR label CONTAINS[c] 'try again'")).firstMatch
                .waitForExistence(timeout: timeout),
            "No error appeared while the API was down"
        )
        XCTAssertFalse(app.tabBars.buttons["Trips"].exists)
        capture("Sign-in while the API is down")

        try fixture.startAPI()
        app.buttons["Sign in"].firstMatch.tap()
        waitForTrips()
    }
}
