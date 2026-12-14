//
//  VoiceMessageLockUITests.swift
//  ConduitUITests
//
//  Voice messages on the composer's mic, end to end in the app (issue
//  3512; the round button's until issue 4082): hold and let go sends,
//  slide away cancels, slide up locks so the recording goes on once the
//  finger lifts, and a locked one pauses, resumes, sends once (recording
//  or paused) or cancels. Taps and drags are XCUITest's synthesized
//  touches on the real button.
//
//  Runs against VoiceMessageUITestFixture (DEBUG): a generated tone in
//  place of the microphone, one synthetic word per second of audio heard,
//  and AppState's own test transport, whose sends the fixture shows in an
//  element this test reads: how many went, to which chat, how long, and
//  with which words.
//

import XCTest

final class VoiceMessageLockUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication.conduit()
        app.launchEnvironment["CONDUIT_UITEST"] = "1"
        app.launchEnvironment["CONDUIT_HIDE_TIPS"] = "1"
        app.launchArguments += [
            "-CONDUIT_UI_TEST_VOICE_MESSAGE",
            "-CONDUIT_UI_TEST_CONNECTED_DASHBOARD", "https://conduit-voice-ui-test.invalid",
        ]
        app.launch()
    }

    // MARK: - Tests

    func testHoldAndLetGoSendsOnceAndSlidingAwayCancels() throws {
        openChat("Voice test A")
        snapshot("1-chat-ready")

        // Slide away: nothing goes.
        let start = button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 1.2, thenDragTo: start.withOffset(CGVector(dx: -160, dy: 0)))
        XCTAssertTrue(recordingBarGone(), "a cancelled hold leaves no recording")
        XCTAssertEqual(sendCount(), 0)

        // Hold, let go: sent once, to this chat.
        button.press(forDuration: 2.2)
        XCTAssertTrue(waitForSends(1))
        XCTAssertTrue(sends.contains("sends=1;"), sends)
        XCTAssertTrue(sends.contains("last=voice-ui-test-chat-a (on screen voice-ui-test-chat-a) [Voice message, 0:0"), sends)
        snapshot("2-hold-release-sent")
    }

    func testSlideUpLocksThenPausesResumesAndSendsOnceWhilePaused() throws {
        openChat("Voice test A")
        lockARecording()
        snapshot("3-locked-recording")

        // Let go: it goes on recording, nothing sent.
        let pause = app.buttons["Pause recording"]
        XCTAssertTrue(pause.waitForExistence(timeout: 5), "a locked recording offers Pause")
        XCTAssertTrue(app.buttons["voiceMessage.cancel"].exists, "and Cancel")
        XCTAssertTrue(button.label == "Send voice message", "the mic is its Send: \(button.label)")
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(sendCount(), 0, "lifting the finger after locking sends nothing")
        let recordingTime = recordingSeconds()
        XCTAssertGreaterThanOrEqual(recordingTime, 2, "still recording hands-free")

        // Pause: the time stops. It takes the touch, though it sits above
        // the composer, outside the chat's edge bar.
        XCTAssertTrue(pause.isHittable, "Pause takes a touch above the composer")
        pause.tap()
        let resume = app.buttons["Resume recording"]
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        let pausedAt = recordingSeconds()
        snapshot("4-paused")
        Thread.sleep(forTimeInterval: 3)
        XCTAssertEqual(recordingSeconds(), pausedAt, "paused time isn't recorded")
        XCTAssertEqual(sendCount(), 0)

        // Resume: the same message goes on.
        resume.tap()
        XCTAssertTrue(app.buttons["Pause recording"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 2)
        XCTAssertGreaterThan(recordingSeconds(), pausedAt, "it records again")

        // Pause again, then Send twice in quick succession: one message.
        app.buttons["Pause recording"].tap()
        XCTAssertTrue(app.buttons["Resume recording"].waitForExistence(timeout: 5))
        let recorded = recordingSeconds()
        // Both touches land while the first send is still on its way.
        button.doubleTap()
        XCTAssertTrue(waitForSends(1))
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(sendCount(), 1, "Send went once: \(sends)")
        XCTAssertTrue(recordingBarGone(), "the second tap neither sent again nor started a recording")
        XCTAssertTrue(sends.contains("last=voice-ui-test-chat-a (on screen voice-ui-test-chat-a)"), sends)
        XCTAssertTrue(sends.contains("[Voice message, \(durationLabel(recorded))"), "its length leaves the pause out: \(sends)")
        snapshot("5-sent-while-paused")
    }

    func testLockedCancelSendsNothingAndTheNextRecordingWorks() throws {
        openChat("Voice test A")
        lockARecording()
        XCTAssertTrue(app.buttons["voiceMessage.cancel"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1.5)
        app.buttons["voiceMessage.cancel"].tap()
        XCTAssertTrue(recordingBarGone(), "cancelled")
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(sendCount(), 0, "a cancelled recording never sends")
        XCTAssertEqual(button.label, "Record voice message")
        snapshot("6-cancelled")

        // A new one after the cancel: locked again, and sent while recording.
        lockARecording()
        XCTAssertTrue(app.buttons["Pause recording"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1.5)
        button.tap()
        XCTAssertTrue(waitForSends(1))
        XCTAssertEqual(sendCount(), 1)
        XCTAssertTrue(sends.contains("voice-ui-test-chat-a"), sends)
    }

    func testTapToRecordStopPreviewAndSendIsUnchanged() throws {
        openChat("Voice test B")
        button.tap()
        let stop = app.buttons["Stop recording"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5), "a tap records with Stop, as before")
        XCTAssertFalse(app.buttons["Pause recording"].exists, "no lock controls on a tapped recording")
        Thread.sleep(forTimeInterval: 2)
        stop.tap()
        let send = app.buttons["Send voice message"]
        XCTAssertTrue(send.waitForExistence(timeout: 5), "the preview's Send")
        snapshot("7-tap-preview")
        XCTAssertEqual(sendCount(), 0, "nothing goes before Send")
        send.tap()
        XCTAssertTrue(waitForSends(1))
        XCTAssertTrue(sends.contains("last=voice-ui-test-chat-b (on screen voice-ui-test-chat-b)"), sends)
    }

    // MARK: - Helpers

    /// The composer's mic, set to Voice message: the same button with the
    /// keyboard up or down (issue 4082).
    private var button: XCUIElement {
        app.buttons["composer.voiceMessage"].firstMatch
    }

    private var sends: String {
        let element = app.descendants(matching: .any)["voiceMessageUITestSends"]
        _ = element.waitForExistence(timeout: 5)
        return (element.value as? String) ?? ""
    }

    private func sendCount() -> Int {
        guard let range = sends.range(of: #"sends=(\d+)"#, options: .regularExpression) else { return -1 }
        return Int(sends[range].dropFirst("sends=".count)) ?? -1
    }

    private func waitForSends(_ count: Int, timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if sendCount() >= count { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return false
    }

    private func openChat(_ title: String) {
        let row = app.staticTexts[title].firstMatch
        app.returnToV2Tabs(revealing: row)
        XCTAssertTrue(row.waitForExistence(timeout: 15), "the fixture's chat \(title) is listed")
        row.tap()
        XCTAssertTrue(button.waitForExistence(timeout: 15), "the composer's mic records voice messages")
    }

    /// Hold the button, then slide straight up past the lock and let go.
    private func lockARecording() {
        let start = button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(
            forDuration: 0.9,
            thenDragTo: start.withOffset(CGVector(dx: 0, dy: -130)),
            withVelocity: .slow,
            thenHoldForDuration: 0.4
        )
    }

    private func recordingBarGone() -> Bool {
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Recording voice message' OR label BEGINSWITH 'Voice message paused'")).firstMatch
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if !row.exists { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return false
    }

    /// The recording row's time, from its accessibility label.
    private func recordingSeconds() -> Int {
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Recording voice message' OR label BEGINSWITH 'Voice message paused'")).firstMatch
        guard row.waitForExistence(timeout: 5),
              let range = row.label.range(of: #"\d+:\d{2}"#, options: .regularExpression) else { return -1 }
        let parts = row.label[range].split(separator: ":").compactMap { Int($0) }
        return parts.count == 2 ? parts[0] * 60 + parts[1] : -1
    }

    private func durationLabel(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
