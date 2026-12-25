//
//  WorkspaceDraftUITests.swift
//  ConduitUITests
//
//  Edits made in the Folder tab's file sheet while a save runs
//  (desktop#2498). The host is made up (WorkspaceDraftUITestFixture, DEBUG)
//  and holds each save until Finish Save, Refuse Save or Time Out Save.
//

import XCTest

final class WorkspaceDraftUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.conduit()
        app.launchEnvironment["CONDUIT_UITEST"] = "1"
        app.launchEnvironment["CONDUIT_HIDE_TIPS"] = "1"
        app.launchArguments += ["-conduitWorkspaceDraftFixture"]
        app.launch()
    }

    /// Words typed back to the original while the save carries others: the
    /// host gets the others, so Cancel asks, and Keep Editing keeps them for
    /// the next save.
    func testCancelAsksAfterAnUndoWhileASaveRuns() throws {
        try startEditing()
        editor.typeText("x")
        let changed = try XCTUnwrap(editor.value as? String)
        XCTAssertNotEqual(changed, "original")
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10), "the save is running")
        editor.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(editor.value as? String, "original")

        cancel.tap()
        XCTAssertTrue(discardQuestion.waitForExistence(timeout: 5), "the undo went without a question")
        app.alerts.buttons["Keep Editing"].tap()
        app.buttons["fixture.finishSave"].tap()
        XCTAssertTrue(save.waitForExistence(timeout: 10), "the first save ended")
        XCTAssertEqual(editor.value as? String, "original")
        save.tap()
        let both = app.staticTexts.matching(NSPredicate(format: "label == %@", "\(changed)|original")).firstMatch
        XCTAssertTrue(both.waitForExistence(timeout: 10), app.debugDescription)
    }

    /// The host wrote the save but answered too late (issue 5372): words
    /// put back to the original meanwhile are still a change, so Cancel asks
    /// and Save sends them.
    func testAnUndoStaysUnsavedAfterASaveThatTimedOut() throws {
        try startEditing()
        editor.typeText("x")
        let changed = try XCTUnwrap(editor.value as? String)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10), "the save is running")
        editor.typeText(XCUIKeyboardKey.delete.rawValue)
        app.buttons["fixture.timeOutSave"].tap()

        XCTAssertTrue(save.waitForExistence(timeout: 10), "the save ended")
        XCTAssertEqual(editor.value as? String, "original")
        XCTAssertTrue(save.isEnabled, "the host has the other words")
        cancel.tap()
        XCTAssertTrue(discardQuestion.waitForExistence(timeout: 5), "the undo went without a question")
        app.alerts.buttons["Keep Editing"].tap()
        save.tap()
        app.buttons["fixture.finishSave"].tap()
        let both = app.staticTexts.matching(NSPredicate(format: "label == %@", "\(changed)|original")).firstMatch
        XCTAssertTrue(both.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(edit.waitForExistence(timeout: 10), "the undo landed without asking to replace it")
    }

    /// The file changed on the host while a save ran, and the host refused
    /// the save: words put back to the original take the host's text.
    func testARefusedSaveLetsAnUndoneDraftTakeTheHostsText() throws {
        try startEditing()
        editor.typeText("x")
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10), "the save is running")
        editor.typeText(XCUIKeyboardKey.delete.rawValue)
        app.buttons["fixture.editOnHost"].tap()
        XCTAssertTrue(changedOnHost.waitForExistence(timeout: 10), "the undo isn't on the host yet")
        app.buttons["fixture.refuseSave"].tap()

        XCTAssertTrue(app.alerts["Couldn't save"].waitForExistence(timeout: 10), app.debugDescription)
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value == %@", "theirs")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(changedOnHost.exists)
    }

    /// The same with other words typed meanwhile: they stay, and the editor
    /// says the file changed.
    func testARefusedSaveKeepsWordsTypedMeanwhile() throws {
        try startEditing()
        editor.typeText("x")
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10), "the save is running")
        editor.typeText("y")
        let typed = try XCTUnwrap(editor.value as? String)
        app.buttons["fixture.editOnHost"].tap()
        app.buttons["fixture.refuseSave"].tap()

        XCTAssertTrue(app.alerts["Couldn't save"].waitForExistence(timeout: 10), app.debugDescription)
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(changedOnHost.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, typed)
        XCTAssertTrue(save.isEnabled)
    }

    /// Nothing typed: Cancel leaves at once. And a save left alone puts its
    /// words in the reader.
    func testCancelAndSaveStayQuietWithNothingToLose() throws {
        try startEditing()
        cancel.tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 5), "Cancel left the editor")
        XCTAssertFalse(discardQuestion.exists)

        try startEditing()
        editor.typeText("x")
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10), "the save is running")
        app.buttons["fixture.finishSave"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 10), "the save ended in the reader")
        XCTAssertFalse(discardQuestion.exists)
    }

    private var editor: XCUIElement { app.textViews.firstMatch }
    private var edit: XCUIElement { app.navigationBars.buttons["Edit"].firstMatch }
    private var save: XCUIElement { app.navigationBars.buttons["Save"].firstMatch }
    private var cancel: XCUIElement { app.navigationBars.buttons["Cancel"].firstMatch }
    private var discardQuestion: XCUIElement { app.alerts["Discard unsaved changes?"] }
    private var changedOnHost: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "This file changed on your Hermes host")).firstMatch
    }

    private func startEditing() throws {
        XCTAssertTrue(edit.waitForExistence(timeout: 20), app.debugDescription)
        edit.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 10), app.debugDescription)
        editor.tap()
        editor.waitForKeyboardFocus()
    }
}
