//
//  WindowBackgroundPictureUITests.swift
//  ConduitUITests
//
//  Settings > Appearance > Window background with a picture set still takes
//  taps (issue 4071; the lock-up #4058 fixed, reported again by a tester
//  on 2026-12-13): Choose Picture… opens the photo picker again, the kind
//  control switches, and Remove clears the picture. Taps are XCUITest's
//  synthesized touches, so anything drawn over the card takes them.
//
//  The picture is seeded by WindowBackgroundUITestFixture (DEBUG): a tall
//  photo kept through the store's real keepPicture, so the test needs no
//  photos in the simulator's library. With #4058 undone it fails at the
//  first Choose Picture… (checked on iOS 26.5 and 27.2 simulators).
//

import XCTest

final class WindowBackgroundPictureUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.conduit()
        app.launchEnvironment["CONDUIT_UITEST"] = "1"
        app.launchEnvironment["CONDUIT_HIDE_TIPS"] = "1"
        app.launchArguments += [
            "-CONDUIT_UI_TEST_WINDOW_BACKGROUND_PICTURE",
            "-CONDUIT_UI_TEST_CONNECTED_DASHBOARD", "https://conduit-background-ui-test.invalid",
        ]
        app.launch()
    }

    func testCardWithAPictureSetStillTakesTaps() throws {
        openWindowBackground()
        let name = app.staticTexts["windowBackground.pictureName"]
        XCTAssertTrue(name.waitForExistence(timeout: 5), "The seeded picture isn't shown. Tree:\n\(app.debugDescription)")
        XCTAssertTrue(name.label.hasPrefix("Tall test photo"), name.label)

        // Choose Picture… opens the picker again with a picture set.
        let choose = app.buttons["windowBackground.choose"]
        tapVisible(choose)
        XCTAssertTrue(waitForPhotoPicker(), "Choose Picture… opened no photo picker. Tree:\n\(app.debugDescription)")
        dismissPhotoPicker()
        XCTAssertTrue(choose.waitForExistence(timeout: 5))

        // The kind control switches away and back.
        let kind = app.segmentedControls["windowBackground.kind"]
        XCTAssertTrue(kind.waitForExistence(timeout: 5))
        tapVisible(kind.buttons["Solid"])
        XCTAssertTrue(choose.waitForNonExistence(timeout: 5), "Solid didn't take the tap")
        tapVisible(kind.buttons["Picture"])
        XCTAssertTrue(choose.waitForExistence(timeout: 5), "Picture didn't take the tap")

        // And Choose Picture… still works after that, then Remove clears it.
        tapVisible(choose)
        XCTAssertTrue(waitForPhotoPicker(), "Choose Picture… opened no photo picker the second time. Tree:\n\(app.debugDescription)")
        dismissPhotoPicker()
        tapVisible(app.buttons["windowBackground.remove"])
        XCTAssertTrue(app.staticTexts["No picture chosen yet."].waitForExistence(timeout: 5), "Remove didn't take the tap")
    }

    // MARK: - Helpers

    private func openWindowBackground() {
        let tab = app.buttons["Settings"].firstMatch
        app.returnToV2Tabs(revealing: tab)
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "Tab bar did not appear. Tree:\n\(app.debugDescription)")
        tab.tap()
        tapVisible(app.buttons["settings.appearance"])
        let choose = app.buttons["windowBackground.choose"]
        XCTAssertTrue(choose.waitForExistence(timeout: 10), "Window background card did not appear. Tree:\n\(app.debugDescription)")
    }

    /// The system photo picker runs out of process; its Cancel or Close control shows through the app's tree.
    private func waitForPhotoPicker(timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pickerDismissControl() != nil { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return false
    }

    /// The picker's Cancel or Close once it's on screen. Its frame decides,
    /// not `isHittable`: asked while the picker slides in, `isHittable`
    /// fails the test itself ("Activation point invalid", Nightly
    /// 2026-12-16) instead of answering false.
    private func pickerDismissControl() -> XCUIElement? {
        let screen = app.frame
        for label in ["Cancel", "Close"] {
            let button = app.buttons[label].firstMatch
            guard button.exists else { continue }
            let frame = button.frame
            if !frame.isEmpty, screen.contains(frame) { return button }
        }
        return nil
    }

    private func dismissPhotoPicker() {
        guard let control = pickerDismissControl() else {
            XCTFail("No Cancel or Close on the photo picker. Tree:\n\(app.debugDescription)")
            return
        }
        // Tapped once the picker has stopped moving, so the tap lands on it.
        waitUntilSettled(control)
        control.tap()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, pickerDismissControl() != nil {
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertNil(pickerDismissControl(), "The photo picker stayed open")
    }

    private func tapVisible(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), "Missing \(element). Tree:\n\(app.debugDescription)")
        for _ in 0..<8 {
            if element.isHittable { break }
            app.swipeUp()
        }
        scrollClearOfTabBar(element)
        XCTAssertTrue(element.isHittable, "\(element) can't be reached")
        waitUntilSettled(element)
        element.tap()
    }

    /// The floating tab bar covers the bottom of Settings, and `isHittable`
    /// is true for a control that lies under it: Remove did after a line
    /// was added above the card (#5556), and its tap chose Places instead.
    /// Drags the page by what's missing, along its edge so no control takes
    /// the drag, until the whole control is above the bar.
    private func scrollClearOfTabBar(_ element: XCUIElement) {
        // The lowest one: a page's back button can be named Settings too.
        let tabs = app.buttons.matching(NSPredicate(format: "label == %@", "Settings")).allElementsBoundByIndex
        guard let barTop = tabs.map(\.frame.minY).max(), barTop > app.frame.midY else {
            XCTFail("Tab bar did not appear. Tree:\n\(app.debugDescription)")
            return
        }
        let limit = barTop - 8
        for _ in 0..<4 {
            waitUntilSettled(element)
            let hidden = element.frame.maxY - limit
            if hidden <= 0 { return }
            let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.7))
            edge.press(
                forDuration: 0.05,
                thenDragTo: edge.withOffset(CGVector(dx: 0, dy: -min(hidden + 60, 300))),
                withVelocity: .slow,
                thenHoldForDuration: 0.2
            )
        }
        waitUntilSettled(element)
        XCTAssertLessThanOrEqual(
            element.frame.maxY, limit,
            "\(element) still reaches under the tab bar. Tree:\n\(app.debugDescription)"
        )
    }

    /// Waits until the element's frame stops moving, so a tap isn't swallowed mid-scroll.
    private func waitUntilSettled(_ element: XCUIElement, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        var last = element.frame
        var stablePolls = 0
        while Date() < deadline, stablePolls < 3 {
            Thread.sleep(forTimeInterval: 0.15)
            let frame = element.frame
            stablePolls = frame == last ? stablePolls + 1 : 0
            last = frame
        }
    }
}
