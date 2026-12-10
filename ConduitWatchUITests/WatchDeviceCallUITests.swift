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

        // Choose Local Live, then actually start the call: selecting the mode
        // only sets it, and the dial comes from the call button.
        let localLive = app.buttons.matching(NSPredicate(format: "label CONTAINS[cd] %@", "Local Live"))
        XCTAssertTrue(localLive.firstMatch.waitForExistence(timeout: 20),
                      "The Local Live entry never appeared.")
        localLive.firstMatch.tap()

        app.buttons["Start a call"].tap()

        // Leaving the idle phase: a call screen is up. On its own this doesn't
        // prove the session opened, since End call shows while preparing too.
        XCTAssertTrue(app.buttons["End call"].waitForExistence(timeout: 10),
                      "The call never left the idle phase.")

        // The real proof: the session connected and Hermes answered out loud.
        let reply = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH[cd] %@", "Hermes:"))
        XCTAssertTrue(reply.firstMatch.waitForExistence(timeout: 30),
                      "The call screen appeared but no session ever answered.")
    }
}
