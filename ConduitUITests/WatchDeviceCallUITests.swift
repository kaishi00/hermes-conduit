import XCTest

/// The Watch dials a Local Live call on its own. The device is seeded through
/// `UITEST_WATCH_DEVICE` because two simulators can't pair over WCSession — so
/// no iPhone is involved and nothing is stubbed beyond the device itself.
/// `UITEST_WATCH_RELAY_URL` sets the relay the device points at.
final class WatchDeviceCallUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testTheWatchDialsItsOwnLocalLiveCall() throws {
        let app = XCUIApplication()
        let deviceJSON = ProcessInfo.processInfo.environment["UITEST_WATCH_DEVICE"] ?? ""
        XCTAssertFalse(deviceJSON.isEmpty, "No seeded device was passed in.")

        app.launchEnvironment["UITEST_WATCH_DEVICE"] = deviceJSON
        app.launch()

        // Start a Local Live call the way a user does.
        let localLive = app.buttons.matching(NSPredicate(format: "label CONTAINS[cd] %@", "Local Live"))
        XCTAssertTrue(localLive.firstMatch.waitForExistence(timeout: 20),
                      "The Local Live entry never appeared.")
        localLive.firstMatch.tap()

        // A device call lands in well under a second; the live call UI proves it.
        XCTAssertTrue(app.buttons["End call"].waitForExistence(timeout: 10),
                      "The call never left the preparing phase.")
    }
}
