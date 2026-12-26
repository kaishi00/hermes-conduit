//
//  StudioFilesUITests.swift
//  ConduitUITests
//
//  Studio's files open on the phone (Eric, 2026-12-24: every Shelf file said
//  "No preview of this file yet.", and a tap on a file in the film's chat
//  did nothing). The media and the chat are made up
//  (StudioFilesUITestFixture, DEBUG); the taps are XCUITest's own touches.
//

import XCTest

final class StudioFilesUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.conduit()
        app.launchEnvironment["CONDUIT_UITEST"] = "1"
        app.launchEnvironment["CONDUIT_HIDE_TIPS"] = "1"
    }

    /// Studio names a Shelf file's kind by its format (mp4, png, wav): each
    /// plays or shows, and a file that is none of them still says it can't.
    func testShelfFilesPlayAndShow() throws {
        app.launchArguments += ["-conduitStudioShelfFixture"]
        app.launch()
        let shelf = app.buttons["Shelf"].firstMatch
        XCTAssertTrue(shelf.waitForExistence(timeout: 15), app.debugDescription)
        shelf.tap()

        try open("Fixture clip", shows: "studio.shelf.player")
        try open("Fixture still", shows: "studio.shelf.picture")
        try open("Fixture sound", shows: "studio.shelf.player")

        row("Fixture archive").tap()
        XCTAssertTrue(noPreview.waitForExistence(timeout: 10), "an archive has no preview to show")
        app.buttons["Done"].firstMatch.tap()
    }

    /// In the film's chat in the Room, a tap on a file reaches it (with no
    /// Hermes signed in it says it couldn't open), and the reply's Copy
    /// still takes none.
    func testFilmChatFilesTakeTaps() throws {
        app.launchArguments += ["-conduitStudioChatFixture"]
        app.launch()
        let take = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "take.mp4")).firstMatch
        XCTAssertTrue(take.waitForExistence(timeout: 15), app.debugDescription)

        let copy = app.buttons["Copy response"].firstMatch
        XCTAssertTrue(copy.exists, app.debugDescription)
        copy.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertFalse(app.buttons["Response copied"].waitForExistence(timeout: 1), "only files and cards take taps here")

        take.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let answered = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "open this file")).firstMatch
        XCTAssertTrue(answered.waitForExistence(timeout: 20), "the reply's file took no tap. Tree:\n\(app.debugDescription)")

        let brief = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "brief.pdf")).firstMatch
        XCTAssertTrue(brief.exists, app.debugDescription)
        brief.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let refused = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "brief.pdf unavailable")).firstMatch
        XCTAssertTrue(refused.waitForExistence(timeout: 20), "the sent file took no tap. Tree:\n\(app.debugDescription)")
    }

    // MARK: - Helpers

    private var noPreview: XCUIElement { app.staticTexts["No preview of this file yet."].firstMatch }

    private func row(_ title: String) -> XCUIElement {
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(title) isn't on the Shelf. Tree:\n\(app.debugDescription)")
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        return row
    }

    private func open(_ title: String, shows identifier: String) throws {
        row(title).tap()
        let shown = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        XCTAssertTrue(shown.waitForExistence(timeout: 15), "\(title) didn't show. Tree:\n\(app.debugDescription)")
        XCTAssertFalse(noPreview.exists)
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.name = title
        picture.lifetime = .keepAlways
        add(picture)
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(shown.waitForNonExistence(timeout: 10))
    }
}
