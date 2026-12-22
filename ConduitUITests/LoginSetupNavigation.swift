import XCTest

/// First-launch navigation shared by the keyboard, wizard and staged connection tests.
/// The `login.` identifiers are set in `Conduit/Views/Login/LoginScreens.swift`; the wizard and
/// keyboard suites name them too, so a rename has to reach all three.
extension XCTestCase {
    func openSetup(_ app: XCUIApplication) {
        let serverField = app.textFields["login.server-url"]
        XCTAssertTrue(serverField.waitForExistence(timeout: 10), "Login screen did not appear. Tree:\n\(app.debugDescription)")

        let setup = app.buttons["login.connection-setup"]
        XCTAssertTrue(setup.waitForExistence(timeout: 5), "Connection Setup entry point missing. Tree:\n\(app.debugDescription)")
        // Join as guest can put Setup below the fold on first launch.
        scrollToCard(setup, in: app)
        XCTAssertTrue(pollHittability(of: setup, timeout: 5), "Connection Setup must be reachable on the login card")
        setup.tap()
    }

    func scrollToCard(_ card: XCUIElement, in app: XCUIApplication) {
        let bounds = app.windows.firstMatch.frame
        for _ in 0..<6 {
            if card.isHittable { return }
            // Scroll toward the card: a card below the fold needs a swipe up,
            // one above it a swipe down.
            if card.frame.midY > bounds.midY { app.swipeUp() } else { app.swipeDown() }
        }
    }

    /// XCUIElement has no waitForHittability; poll isHittable on a deadline.
    func pollHittability(of element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.isHittable { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return element.isHittable
    }
}
