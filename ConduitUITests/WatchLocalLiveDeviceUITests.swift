import XCTest

/// The Watch's own Local Live device, registered by the iPhone and readable
/// in Settings. Uses a live dashboard so the registration round trip is real.
/// `-CONDUIT_UI_TEST_DASHBOARD_URL` sets the host and
/// `-CONDUIT_UI_TEST_PASSWORD` signs in as `admin`.
final class WatchLocalLiveDeviceUITests: XCTestCase {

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
    func testTheWatchGetsItsOwnLocalLiveDevice() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-CONDUIT_UI_TEST_DASHBOARD_URL", ProcessInfo.processInfo.environment["UITEST_URL"] ?? "http://127.0.0.1:9119",
            "-CONDUIT_UI_TEST_PASSWORD", ProcessInfo.processInfo.environment["UITEST_PASSWORD"] ?? "6b90f6b0b2554a39",
        ]
        app.launch()

        // Sign in if the app opened on the connection screen.
        let field = app.textFields[Id.url]
        if field.waitForExistence(timeout: 8) {
            field.tap()
            field.typeText(ProcessInfo.processInfo.environment["UITEST_URL"] ?? "http://127.0.0.1:9119")
            app.buttons[Id.next].tap()

            let user = app.secureTextFields[Id.password]
            if user.waitForExistence(timeout: 8) {
                user.tap()
                user.typeText(ProcessInfo.processInfo.environment["UITEST_PASSWORD"] ?? "6b90f6b0b2554a39")
            }
            app.buttons[Id.next].tap()
        }

        // The toggle exists and the app knows about the device.
        XCTAssertTrue(app.otherElements[Id.deviceStart]
                        .waitForExistence(timeout: 25)
                      || app.switches[Id.deviceStart].waitForExistence(timeout: 5)
                      || app.cells[Id.deviceStart].waitForExistence(timeout: 5),
                      "The Watch Local Live setting never appeared.")
    }
}
