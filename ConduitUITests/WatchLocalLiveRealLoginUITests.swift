import XCTest

/// Real login: no stubbed launch arguments. Types the dashboard URL and the
/// admin credentials into the live connection flow, then asserts the app
/// reached a signed-in state and that the Watch Local Live setting exists.
/// `-UITEST_URL` / `-UITEST_PASSWORD` pass the values as *user defaults* so
/// the app reads them natively.
final class WatchLocalLiveRealLoginUITests: XCTestCase {

    private enum Id {
        static let url = "setup.url"
        static let username = "setup.username"
        static let password = "setup.password"
        static let next = "setup.next"
        static let deviceStart = "watch.localLiveDeviceStart"
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testRealDashboardLoginReachesTheWatchSetting() throws {
        let defaults = UserDefaults.standard
        let url = defaults.string(forKey: "UITEST_URL") ?? "http://127.0.0.1:9119"
        let pw = defaults.string(forKey: "UITEST_PASSWORD") ?? ""

        let app = XCUIApplication()
        app.launchArguments += ["-UITEST_URL", url, "-UITEST_PASSWORD", pw]
        app.launch()

        // Step 1: the dashboard address.
        let field = app.textFields[Id.url]
        XCTAssertTrue(field.waitForExistence(timeout: 15), "No address field appeared.")
        field.tap()
        field.typeText(url)
        app.buttons[Id.next].tap()

        // Step 2: credentials.
        XCTAssertTrue(app.buttons[Id.next].waitForExistence(timeout: 15),
                      "Never advanced to the credentials step.")
        let user = app.textFields[Id.username]
        if user.waitForExistence(timeout: 5) {
            user.tap()
            user.typeText("admin")
        }
        let pass = app.secureTextFields[Id.password].exists
            ? app.secureTextFields[Id.password]
            : app.textFields[Id.password]
        pass.tap()
        pass.typeText(pw)
        app.buttons[Id.next].tap()

        // `setup.next` stops existing after credentials: the staged connection
        // test runs next and lands on Review. Drive it to the end.
        let run = app.buttons["setup.test.run"]
        if run.waitForExistence(timeout: 15) {
            run.tap()
            // A successful test advances straight to Review, so the page's own
            // Continue button may never appear: wait for the next real gate.
            XCTAssertTrue(app.buttons["setup.use-settings"].waitForExistence(timeout: 40),
                          "The connection test never reached Review.")
        }
        let continueTest = app.buttons["setup.test.continue"]
        if continueTest.waitForExistence(timeout: 5) { continueTest.tap() }
        let useSettings = app.buttons["setup.use-settings"]
        if useSettings.waitForExistence(timeout: 10) { useSettings.tap() }

        // Step 3: signed in — open CarPlay & Watch, where the setting lives.
        let carplay = app.buttons["settings.carplay-watch"]
        if !carplay.waitForExistence(timeout: 5) {
            app.buttons["Settings"].tap()
            XCTAssertTrue(carplay.waitForExistence(timeout: 15),
                          "CarPlay & Watch never opened from Settings.")
        }
        carplay.tap()

        let reached = app.otherElements[Id.deviceStart].waitForExistence(timeout: 30)
            || app.switches[Id.deviceStart].waitForExistence(timeout: 5)
            || app.cells[Id.deviceStart].waitForExistence(timeout: 5)
        XCTAssertTrue(reached, "Login completed but the Watch setting never appeared.")
    }
}
