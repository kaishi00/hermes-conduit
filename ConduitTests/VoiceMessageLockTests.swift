//
//  VoiceMessageLockTests.swift
//  ConduitTests
//
//  Voice messages, slide up to lock (issue 3512): a held recording locked
//  goes on hands-free; locked, it pauses capture and resumes into the same
//  message, and Send (recording or paused) sends it once, to the chat it
//  was made for, while Cancel sends nothing. A release, a cancel or a late
//  start never sends twice, sends a newer recording, or brings a cancelled
//  one back. The audio is a test source the test feeds by hand, never the
//  microphone.
//

import AVFAudio
import XCTest
@testable import Conduit

@MainActor
final class VoiceMessageLockTests: XCTestCase {

    // MARK: - Lock

    func testSlidingUpLocksAHeldRecordingSoLettingGoNoLongerSends() async {
        let rig = Rig()
        await rig.recorder.start(sessionID: "chat-a")
        XCTAssertFalse(rig.recorder.lock(), "only a held recording locks")

        rig.recorder.isHeld = true
        XCTAssertTrue(rig.recorder.lock())

        XCTAssertFalse(rig.recorder.isHeld, "letting go no longer sends it")
        XCTAssertTrue(rig.recorder.isLocked)
        XCTAssertEqual(rig.recorder.phase, .recording, "it goes on hands-free")
        XCTAssertFalse(rig.recorder.lock(), "locks once")
        rig.recorder.cancel()
    }

    // MARK: - Pause and resume

    func testPauseStopsCaptureAndResumeRecordsIntoTheSameMessage() async throws {
        let rig = Rig()
        await rig.recorder.start(sessionID: "chat-a")
        let take = rig.recorder.take
        rig.feed(seconds: 2)

        rig.recorder.pause()
        XCTAssertEqual(rig.recorder.phase, .paused)
        XCTAssertEqual(rig.source.pauses, 1, "the source itself stops capturing")
        XCTAssertEqual(rig.recorder.meter.elapsed, 2, accuracy: 0.001)
        // A buffer the audio thread had already taken, and paused time,
        // add nothing.
        rig.source.emit(seconds: 1)
        rig.clock.advance(5)

        rig.recorder.resume()
        XCTAssertEqual(rig.recorder.phase, .recording)
        XCTAssertEqual(rig.source.resumes, 1)
        XCTAssertEqual(rig.source.starts, 1, "the same capture resumes, not a new recording")
        XCTAssertEqual(rig.recorder.take, take, "still the same message")
        rig.feed(seconds: 1)

        let stopped = await rig.recorder.stop()
        let recording = try XCTUnwrap(stopped)
        XCTAssertEqual(recording.duration, 3, accuracy: 0.001, "the length leaves the pause out")
        XCTAssertEqual(recording.transcript, "heard 144000 frames", "the words heard only the recorded audio")
        let file = try AVAudioFile(forReading: recording.url)
        let seconds = Double(file.length) / file.processingFormat.sampleRate
        XCTAssertEqual(seconds, 3, accuracy: 0.25, "one file holds both stretches and not the paused one")
        rig.recorder.cancel()
    }

    func testPauseAndResumeAreIgnoredOutsideTheirStates() async {
        let rig = Rig()
        rig.recorder.pause()
        rig.recorder.resume()
        XCTAssertEqual(rig.recorder.phase, .idle)

        await rig.recorder.start(sessionID: "chat-a")
        rig.recorder.resume()
        XCTAssertEqual(rig.source.resumes, 0, "a recording that isn't paused doesn't resume")
        rig.recorder.pause()
        rig.recorder.pause()
        XCTAssertEqual(rig.source.pauses, 1, "a second Pause does nothing")
        rig.recorder.cancel()
    }

    func testTheMicrophoneGoingAwayWhilePausedKeepsTheRecordingReadyToSend() async throws {
        let rig = Rig()
        await rig.recorder.start(sessionID: "chat-a")
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 2)
        rig.recorder.pause()

        AudioSessionInterruption.began.post()
        try await waitUntil { rig.recorder.phase == .recorded }
        let recording = try XCTUnwrap(rig.recorder.recording)
        XCTAssertEqual(recording.duration, 2, accuracy: 0.001, "what was recorded before the pause is kept")
        XCTAssertFalse(rig.recorder.isLocked, "the preview takes over from the locked controls")
        rig.recorder.cancel()
    }

    func testAStopQueuedForAnEarlierTakeLeavesTheNextRecordingAlone() async throws {
        let rig = Rig()
        await rig.recorder.start(sessionID: "chat-a")
        rig.feed(seconds: 1)

        // The microphone goes away; its stop is queued, then Cancel and a
        // new recording come in before it runs.
        AudioSessionInterruption.began.post()
        await Task.yield()
        rig.recorder.cancel()
        await rig.recorder.start(sessionID: "chat-a")
        rig.feed(seconds: 1)

        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(rig.recorder.phase, .recording, "the earlier take's stop doesn't reach the new one")
        XCTAssertNil(rig.recorder.recording)
        rig.recorder.cancel()
    }

    func testTheLengthCapCountsRecordedTimeNotPausedTime() async throws {
        let rig = Rig()
        await rig.recorder.start(sessionID: "chat-a")
        rig.clock.advance(VoiceMessageRecorder.maximumDuration - 60)
        rig.recorder.pause()
        rig.clock.advance(30 * 60)
        rig.recorder.resume()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(rig.recorder.phase, .recording, "14 minutes recorded, however long it was paused")

        rig.clock.advance(61)
        try await waitUntil { rig.recorder.phase == .recorded }
        XCTAssertEqual(rig.recorder.recording?.duration ?? 0, VoiceMessageRecorder.maximumDuration, accuracy: 2)
        rig.recorder.cancel()
    }

    // MARK: - Voice Message launch (issue 3826)

    /// The Voice Message control's new chat records at once, for that chat.
    func testAVoiceMessageLaunchRecordsInTheChatItCreated() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        harness.appState.shownChat.newChatOpenedSessionID = "chat-a"

        harness.appState.startVoiceMessageInNewChat(recorder: rig.recorder)
        try await waitUntil { rig.recorder.isActive }

        XCTAssertEqual(rig.recorder.sessionID, "chat-a")
        rig.recorder.cancel()
    }

    /// Another chat opened before the recording started keeps its own
    /// composer: nothing records there.
    func testAVoiceMessageLaunchLeavesAChatOpenedInBetweenAlone() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        harness.appState.shownChat.newChatOpenedSessionID = "chat-a"

        harness.appState.startVoiceMessageInNewChat(recorder: rig.recorder)
        harness.appState.activeSessionId = "chat-b"
        for _ in 0..<100 { await Task.yield() }

        XCTAssertFalse(rig.recorder.isActive)
        XCTAssertNil(rig.recorder.sessionID)
    }

    /// A recording already running is left alone.
    func testAVoiceMessageLaunchLeavesARunningRecordingAlone() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-b", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        openChat("chat-a", in: harness)
        harness.appState.shownChat.newChatOpenedSessionID = "chat-a"
        let take = rig.recorder.take

        harness.appState.startVoiceMessageInNewChat(recorder: rig.recorder)
        for _ in 0..<100 { await Task.yield() }

        XCTAssertEqual(rig.recorder.sessionID, "chat-b")
        XCTAssertEqual(rig.recorder.take, take, "no new recording started")
        rig.recorder.cancel()
    }

    // MARK: - Send

    func testSendWhilePausedSendsOnceToTheChatItWasRecordedIn() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        XCTAssertTrue(rig.recorder.lock())
        rig.feed(seconds: 2)
        rig.recorder.pause()
        let take = rig.recorder.take

        // Send tapped twice in a row.
        async let first = harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)
        async let second = harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)
        let results = await [first, second]

        XCTAssertEqual(results.filter { $0 }.count, 1, "one of the two taps sends")
        XCTAssertEqual(harness.transport.uploads, ["chat-a"])
        XCTAssertEqual(harness.transport.prompts.count, 1, "the message goes once")
        XCTAssertEqual(harness.transport.prompts.first?.session, "chat-a")
        XCTAssertTrue(harness.transport.prompts.first?.text.contains("[Voice message, 0:02. Transcript:]\nheard 96000 frames") ?? false,
                      harness.transport.prompts.first?.text ?? "nothing sent")
        XCTAssertEqual(rig.recorder.phase, .idle)
        XCTAssertFalse(rig.recorder.isLocked)
    }

    func testSendWhileRecordingStopsAndSendsOnce() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)

        let sent = await harness.appState.sendVoiceMessageWhenStopped(take: rig.recorder.take, recorder: rig.recorder)

        XCTAssertTrue(sent)
        XCTAssertEqual(rig.source.stops, 1, "capture stops before it goes")
        XCTAssertEqual(harness.transport.prompts.map(\.session), ["chat-a"])
        XCTAssertEqual(rig.recorder.phase, .idle)
    }

    func testAHeldRecordingLetGoStillSendsOnce() async {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.feed(seconds: 1)
        let take = rig.recorder.take
        // The button's release clears the hold, then sends the take.
        rig.recorder.isHeld = false

        let sent = await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)
        let again = await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)

        XCTAssertTrue(sent)
        XCTAssertFalse(again, "a sent take is gone")
        XCTAssertEqual(harness.transport.prompts.map(\.session), ["chat-a"])
    }

    func testCancelWhileLockedSendsNothingAndTheNextRecordingStartsClean() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 2)
        rig.recorder.pause()
        let take = rig.recorder.take
        let file = try XCTUnwrap(rig.newestVoiceMessageFile())

        rig.recorder.cancel()

        XCTAssertEqual(rig.recorder.phase, .idle)
        XCTAssertFalse(rig.recorder.isLocked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the recording is thrown away")
        let sent = await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)
        XCTAssertFalse(sent, "a cancelled take never sends")
        XCTAssertTrue(harness.transport.prompts.isEmpty)

        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        XCTAssertEqual(rig.recorder.phase, .recording)
        XCTAssertNotEqual(rig.recorder.take, take)
        XCTAssertFalse(rig.recorder.isLocked)
        XCTAssertFalse(rig.recorder.isHeld)
        XCTAssertEqual(rig.recorder.meter.elapsed, 0)
        rig.recorder.cancel()
    }

    func testASentMessageGoesToItsOwnChatWhenAnotherOpensBeforeItGoes() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)
        let take = rig.recorder.take
        let file = try XCTUnwrap(rig.newestVoiceMessageFile())

        // Send tapped, then chat B opened before it went.
        harness.appState.activeSessionId = "chat-b"
        let sent = await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)

        XCTAssertTrue(sent)
        XCTAssertEqual(harness.transport.uploads, ["chat-a"], "its audio goes up to its own chat")
        XCTAssertEqual(harness.transport.prompts.map(\.session), ["chat-a"], "nothing goes to chat B")
        XCTAssertTrue(harness.transport.prompts.first?.text.contains("[Voice message, 0:01. Transcript:]") ?? false,
                      harness.transport.prompts.first?.text ?? "nothing sent")
        XCTAssertTrue(harness.transport.prompts.first?.text.contains("@file:/test/voice.m4a") ?? false, "with its audio")
        XCTAssertEqual(rig.recorder.phase, .idle, "the recorder is free for chat B")
        XCTAssertTrue(rig.store.messages().isEmpty, "sent: no longer kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(rig.recorder.errorMessage)
    }

    func testASentMessageForAChatLeftMidReplyWaitsItsTurnThere() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)
        let take = rig.recorder.take

        // Chat A left mid-reply, still followed, then chat B opened.
        harness.appState.backgroundChats = [
            BackgroundChat(sessionIDs: ["chat-a"], durableSessionID: "chat-a", title: "chat-a", dashboardID: UUID(),
                           profile: "default", isBotChat: false, rows: [], streamingText: "Working on it")
        ]
        harness.appState.activeSessionId = "chat-b"
        let sent = await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)

        XCTAssertTrue(sent)
        XCTAssertEqual(harness.transport.queuedPrompts, ["chat-a"], "queued behind its chat's reply, never steering it")
        XCTAssertEqual(harness.transport.prompts.map(\.session), ["chat-a"])
        XCTAssertTrue(rig.store.messages().isEmpty)
    }

    func testASentMessageForAChatBackOnScreenMidReplyWaitsItsTurnThere() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)
        let take = rig.recorder.take

        let gate = Gate()
        harness.transport.uploadGate = gate
        harness.appState.activeSessionId = "chat-b"
        let send = Task { await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder) }
        try await waitUntil { harness.transport.uploads == ["chat-a"] }
        // Back in chat A while its audio goes up, its reply running.
        harness.appState.activeSessionId = "chat-a"
        harness.appState.turnState = .running
        gate.open()
        let sent = await send.value

        XCTAssertTrue(sent)
        XCTAssertEqual(harness.transport.queuedPrompts, ["chat-a"], "queued behind the reply on screen, never steering it")
    }

    /// Issue 5246: a message sent on screen while a reply runs follows the
    /// chat's During a response, as typed words do.
    func testAMessageSentWhileAReplyRunsSteersOrQueuesByTheChatsSetting() async throws {
        for (mode, steers) in [(BusyInputMode.steer, true), (.queue, false)] {
            let rig = Rig()
            let harness = makeHarness()
            openChat("chat-a", in: harness)
            harness.appState.busyInputMode = mode
            harness.appState.turnState = .running
            await harness.appState.startVoiceMessage(recorder: rig.recorder)
            rig.recorder.isHeld = true
            rig.recorder.lock()
            rig.feed(seconds: 1)

            let sent = await harness.appState.sendVoiceMessageWhenStopped(take: rig.recorder.take, recorder: rig.recorder)

            XCTAssertTrue(sent, "\(mode)")
            XCTAssertNil(rig.recorder.errorMessage)
            XCTAssertEqual(rig.recorder.phase, .idle)
            XCTAssertTrue(rig.store.messages().isEmpty, "sent: no longer kept")
            if steers {
                let words = try XCTUnwrap(harness.transport.steers.first)
                XCTAssertEqual(harness.transport.steers.count, 1)
                XCTAssertFalse(words.isEmpty)
                XCTAssertFalse(words.contains("[Voice message"), "only what was said: \(words)")
                XCTAssertTrue(harness.transport.prompts.isEmpty)
                XCTAssertTrue(harness.transport.uploads.isEmpty, "a steer takes no audio")
            } else {
                XCTAssertTrue(harness.transport.steers.isEmpty)
                XCTAssertEqual(harness.transport.queuedPrompts, ["chat-a"])
                XCTAssertTrue(harness.transport.prompts.first?.text.contains("@file:/test/voice.m4a") ?? false, "with its audio")
            }
        }
    }

    func testAMessageWithNoWordsWaitsItsTurnWithItsAudioWhateverTheSetting() async throws {
        let rig = Rig(hearsWords: false)
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        harness.appState.busyInputMode = .steer
        harness.appState.turnState = .running
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)

        let sent = await harness.appState.sendVoiceMessageWhenStopped(take: rig.recorder.take, recorder: rig.recorder)

        XCTAssertTrue(sent)
        XCTAssertTrue(harness.transport.steers.isEmpty)
        XCTAssertEqual(harness.transport.queuedPrompts, ["chat-a"])
    }

    /// Words that stop short of the recording never go without its audio.
    func testAMessageWhoseRecognizerFailedWaitsItsTurnWithItsAudio() async throws {
        for moment in FailingRecognizer.Moment.allCases {
            let rig = Rig(fails: moment)
            let harness = makeHarness()
            openChat("chat-a", in: harness)
            harness.appState.busyInputMode = .steer
            harness.appState.turnState = .running
            await harness.appState.startVoiceMessage(recorder: rig.recorder)
            rig.recorder.isHeld = true
            rig.recorder.lock()
            if moment == .recording {
                for _ in 0..<100 where rig.recorder.meter.transcript.isEmpty { await Task.yield() }
                XCTAssertEqual(rig.recorder.meter.transcript, "only the start")
            }
            rig.feed(seconds: 1)

            let sent = await harness.appState.sendVoiceMessageWhenStopped(take: rig.recorder.take, recorder: rig.recorder)

            XCTAssertTrue(sent, "\(moment)")
            XCTAssertTrue(harness.transport.steers.isEmpty, "\(moment)")
            XCTAssertEqual(harness.transport.queuedPrompts, ["chat-a"], "\(moment)")
            let prompt = try XCTUnwrap(harness.transport.prompts.first?.text)
            XCTAssertTrue(prompt.contains("@file:/test/voice.m4a"), "with its audio")
            XCTAssertTrue(prompt.contains("Partial transcript"), prompt)
            XCTAssertTrue(prompt.contains("only the start"), prompt)
        }
    }

    // MARK: - With the composer's files (issue 5631)

    private func photo() throws -> Attachment {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("receipt-\(UUID().uuidString).jpg")
        try Data([1]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return Attachment(id: UUID().uuidString, name: "receipt.jpg", uri: url.absoluteString, mimeType: "image/jpeg", kind: .image)
    }

    func testTheComposersPhotosGoWithAVoiceMessageAndKeepItFromSteering() async throws {
        for running in [false, true] {
            let rig = Rig()
            let harness = makeHarness()
            openChat("chat-a", in: harness)
            harness.appState.busyInputMode = .steer
            if running { harness.appState.turnState = .running }
            await harness.appState.startVoiceMessage(recorder: rig.recorder)
            rig.recorder.isHeld = true
            rig.recorder.lock()
            rig.feed(seconds: 1)

            let picture = try photo()
            let sent = await harness.appState.sendVoiceMessageWhenStopped(
                take: rig.recorder.take, files: [picture], recorder: rig.recorder
            )

            XCTAssertTrue(sent)
            XCTAssertEqual(harness.transport.uploads, ["chat-a", "chat-a"], "the audio and the photo")
            XCTAssertEqual(harness.transport.prompts.count, 1, "one message")
            XCTAssertTrue(harness.transport.steers.isEmpty)
            XCTAssertEqual(harness.transport.queuedPrompts.isEmpty, !running, "files wait their turn")
            XCTAssertEqual(harness.appState.messages.last { $0.role == .user }?.attachments?.count, 2)
        }
    }

    /// The plugin sends one file, so with a photo along the phone sends it.
    func testAMessageHermesWritesOutGoesFromThePhoneWithItsPhotos() async throws {
        for other in [nil, "chat-b"] {
            let rig = Rig(fails: .settling)
            let (harness, asked) = arrivalHarness([["state": "sent", "status": "started", "text": "x"]])
            // Its words as heard here stand in, with no Hermes to ask.
            await harness.appState.startVoiceMessage(recorder: rig.recorder)
            rig.recorder.isHeld = true
            rig.recorder.lock()
            rig.feed(seconds: 1)
            let take = rig.recorder.take
            if let other { harness.appState.activeSessionId = other }

            let picture = try photo()
            let sent = await harness.appState.sendVoiceMessageWhenStopped(take: take, files: [picture], recorder: rig.recorder)

            XCTAssertTrue(sent)
            XCTAssertTrue(asked.calls.isEmpty)
            XCTAssertEqual(harness.transport.uploads, ["chat-a", "chat-a"])
            XCTAssertEqual(harness.transport.prompts.map(\.session), ["chat-a"])
            XCTAssertTrue(rig.store.messages().isEmpty)
        }
    }

    // MARK: - Written out by Hermes (issue 5291)

    /// A chat on a Hermes that writes voice messages out, whose answers are
    /// `answers` in turn, the last one again and again.
    private func arrivalHarness(_ answers: [[String: Any]]) -> (harness: Harness, asked: Asked) {
        UserDefaults.standard.set(DictationEngine.hermes.rawValue, forKey: VoiceMessageEngine.preferenceKey)
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: VoiceMessageEngine.preferenceKey) }
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        harness.appState.notifierPlugin.state = .reported(version: "9.0.0", capabilities: [VoiceMessageArrival.capability])
        harness.appState.client?.voiceMessageFiles["@file:/test/voice.m4a"] = "/test/voice.m4a"
        let asked = Asked()
        harness.appState.voiceMessageRequester = { path, method, body in
            asked.calls.append((method, path, body))
            return answers[min(asked.calls.count, answers.count) - 1]
        }
        return (harness, asked)
    }

    @MainActor
    private final class Asked {
        var calls: [(method: String, path: String, body: [String: Any]?)] = []
    }

    private func recordAndSend(_ rig: Rig, in harness: Harness, leavingFor other: String? = nil) async -> Bool {
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)
        let take = rig.recorder.take
        if let other { harness.appState.activeSessionId = other }
        return await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)
    }

    func testAMessageHermesWritesOutGoesUpOnceAndItsBubbleTakesTheWords() async throws {
        let rig = Rig(fails: .settling)
        let whole = "@file:/test/voice.m4a\n\n[Voice message, 0:01. Transcript:]\nmeet at noon"
        let (harness, asked) = arrivalHarness([["state": "writing"], ["state": "sent", "status": "started", "text": whole]])

        let sent = await recordAndSend(rig, in: harness)

        XCTAssertTrue(sent)
        XCTAssertEqual(harness.transport.uploads, ["chat-a"])
        XCTAssertTrue(harness.transport.prompts.isEmpty, "Hermes sent it")
        XCTAssertEqual(asked.calls.map { $0.method }, ["POST", "GET"])
        let body = try XCTUnwrap(asked.calls.first?.body)
        XCTAssertEqual(body["session_id"] as? String, "chat-a")
        XCTAssertEqual(body["path"] as? String, "/test/voice.m4a")
        XCTAssertEqual(body["ref"] as? String, "@file:/test/voice.m4a")
        XCTAssertNotNil((body["turn_surface"] as? [String: Any])?["surface"])
        XCTAssertEqual(harness.appState.messages.last?.content, "[Voice message, 0:01. Transcript:]\nmeet at noon")
        XCTAssertEqual(rig.recorder.phase, .idle)
        XCTAssertTrue(rig.store.messages().isEmpty, "sent: no longer kept")
    }

    func testAReplyThatTookTheWordsOfAMessageHermesWroteShowsThemAlone() async throws {
        let rig = Rig(fails: .settling)
        let (harness, asked) = arrivalHarness([["state": "sent", "status": "steered", "text": "make it nine"]])
        harness.appState.busyInputMode = .steer
        harness.appState.turnState = .running

        let sent = await recordAndSend(rig, in: harness)

        XCTAssertTrue(sent)
        XCTAssertEqual(asked.calls.first?.body?["busy"] as? String, "steer")
        XCTAssertTrue(harness.transport.queuedPrompts.isEmpty)
        let row = try XCTUnwrap(harness.appState.messages.last { $0.role == .user })
        XCTAssertEqual(row.content, "make it nine")
        XCTAssertNil(row.attachments)
    }

    func testAMessageHermesDidNotSendGoesFromThePhone() async throws {
        let rig = Rig(fails: .settling)
        let (harness, _) = arrivalHarness([["state": "failed", "error": "no"]])

        let sent = await recordAndSend(rig, in: harness)

        XCTAssertTrue(sent)
        XCTAssertEqual(harness.transport.uploads, ["chat-a"], "its audio is there already")
        let prompt = try XCTUnwrap(harness.transport.prompts.first)
        XCTAssertTrue(prompt.text.hasPrefix("@file:/test/voice.m4a\n\n[Voice message, 0:01."), prompt.text)
        XCTAssertTrue(rig.store.messages().isEmpty)
    }

    func testAMessageNobodyCanConfirmComesBackSayingSo() async throws {
        let rig = Rig(fails: .settling)
        let (harness, _) = arrivalHarness([["state": "unsure"]])

        let sent = await recordAndSend(rig, in: harness)

        XCTAssertFalse(sent)
        XCTAssertTrue(harness.transport.prompts.isEmpty, "never sent a second time on its own")
        XCTAssertEqual(rig.recorder.phase, .recorded)
        XCTAssertEqual(rig.recorder.errorMessage, VoiceMessageRecorder.mayAlreadyBeInTheChatNote)
        rig.recorder.cancel()
    }

    /// Another dashboard came on screen after the audio went up: that one
    /// never hears of this chat, and the message goes over its own connection.
    func testAMessageIsHandedOverOnlyOnTheConnectionItsFileWentUpOn() async throws {
        let (harness, asked) = arrivalHarness([["state": "sent", "status": "started", "text": "x"]])
        let recordedOn = try XCTUnwrap(harness.appState.client)
        openChat("chat-b", in: harness)
        XCTAssertFalse(harness.appState.client === recordedOn)

        let sent = try await harness.appState.sendVoiceMessageOnArrival(
            seconds: 1, reference: "@file:/test/voice.m4a", sessionID: "chat-a", client: recordedOn, busy: .queue
        )

        XCTAssertNil(sent)
        XCTAssertTrue(asked.calls.isEmpty)
    }

    /// The bridge says the same "not ready" for a request it never sent and
    /// for one whose answer it dropped: only the second may have been taken.
    func testARequestThatWentOutBeforeItsBridgeWasLetGoMayHaveBeenTaken() async throws {
        for goesOut in [true, false] {
            let held = HeldDashboardRequests(baseURL: "https://one.example")
            let bridge = held.bridge
            bridge.loadWithoutPageForTesting = { [weak bridge] request in
                bridge?.invalidate()
                let url = try XCTUnwrap(request.url)
                return (Data(), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 504, httpVersion: nil, headerFields: nil)))
            }
            if !goesOut { bridge.invalidate() }
            do {
                _ = try await VoiceMessageArrival.ask(bridge, path: VoiceMessageArrival.path, method: "POST", body: ["id": "voice-1"])
                XCTFail("goesOut \(goesOut): answered")
            } catch {
                XCTAssertEqual(VoiceMessageArrival.wasUnanswered(error), goesOut)
            }
            held.shutdown()
        }
    }

    func testAMessageForAChatThatWasLeftIsWrittenOutThereAndNeverSteers() async throws {
        let rig = Rig(fails: .settling)
        let (harness, asked) = arrivalHarness([["state": "sent", "status": "queued", "text": "x"]])
        harness.appState.busyInputMode = .steer

        let sent = await recordAndSend(rig, in: harness, leavingFor: "chat-b")

        XCTAssertTrue(sent)
        XCTAssertEqual(asked.calls.first?.body?["session_id"] as? String, "chat-a")
        XCTAssertEqual(asked.calls.first?.body?["busy"] as? String, "queue")
        XCTAssertTrue(harness.transport.prompts.isEmpty)
        XCTAssertTrue(rig.store.messages().isEmpty)
    }

    func testAHandOverNothingAnsweredIsAskedAgainUnderTheSameId() async throws {
        let message = VoiceMessageArrival.Message(
            id: "voice-1", sessionID: "s", file: "/v.m4a", reference: "@file:/v.m4a", seconds: 2, busy: .queue, surface: nil
        )
        var ids: [String?] = []
        let sent = try await VoiceMessageArrival.send(message, wait: { _ in }) { _, _, body in
            ids.append(body?["id"] as? String)
            if ids.count == 1 { throw URLError(.timedOut) }
            return ["state": "sent", "status": "queued", "text": "hi", "admission_id": "a1"]
        }
        XCTAssertEqual(ids, ["voice-1", "voice-1"])
        XCTAssertEqual(sent, VoiceMessageArrival.Sent(text: "hi", outcome: .queued, admissionID: "a1"))

        // A Hermes that can't leaves it to the phone; one that forgot it can't say.
        let refused = try await VoiceMessageArrival.send(message, wait: { _ in }) { _, _, _ in
            throw DashboardTicketBridgeError.http(status: 501, detail: "no session API")
        }
        XCTAssertNil(refused)
        do {
            _ = try await VoiceMessageArrival.send(message, wait: { _ in }) { _, method, _ in
                if method == "GET" { throw DashboardTicketBridgeError.http(status: 404, detail: "No such voice message here") }
                return ["state": "writing"]
            }
            XCTFail("a forgotten message may have gone")
        } catch {
            XCTAssertTrue(error is VoiceMessageArrival.UnconfirmedError)
        }
    }

    func testAMessageHermesMayHaveTakenIsNeverCalledSentOrUnsent() async throws {
        let message = VoiceMessageArrival.Message(
            id: "voice-1", sessionID: "s", file: "/v.m4a", reference: "@file:/v.m4a", seconds: 2, busy: .queue, surface: nil
        )
        func unconfirmed(
            reachable: () -> Bool = { true }, _ answer: (_ method: String) throws -> [String: Any]
        ) async -> Bool {
            do {
                _ = try await VoiceMessageArrival.send(message, reachable: reachable, wait: { _ in }) { _, method, _ in
                    try answer(method)
                }
                return false
            } catch {
                return error is VoiceMessageArrival.UnconfirmedError
            }
        }

        // A refusal after a try nothing answered says nothing about that try.
        var asked = 0
        let refusedLater = await unconfirmed { _ in
            asked += 1
            throw DashboardTicketBridgeError.http(status: asked == 1 ? 504 : 503, detail: "")
        }
        XCTAssertTrue(refusedLater)
        XCTAssertEqual(asked, VoiceMessageArrival.handOverTries)

        // Another dashboard on screen: it is never asked, and nothing says it went.
        var here = true
        asked = 0
        let leftBeforeRetry = await unconfirmed(reachable: { here }) { _ in
            asked += 1
            here = false
            throw URLError(.timedOut)
        }
        XCTAssertTrue(leftBeforeRetry)
        XCTAssertEqual(asked, 1)
        here = true
        asked = 0
        let leftWhileWriting = await unconfirmed(reachable: { here }) { _ in
            asked += 1
            here = false
            return ["state": "writing"]
        }
        XCTAssertTrue(leftWhileWriting)
        XCTAssertEqual(asked, 1)

        let neverDone = await unconfirmed { _ in ["state": "writing"] }
        XCTAssertTrue(neverDone, "a Hermes that writes for ever is given up on")
    }

    func testAKeptMessageSentBeforeThePluginIsReadIsWrittenOutFromThePhone() async throws {
        let rig = Rig(fails: .settling)
        let (harness, asked) = arrivalHarness([["state": "sent"]])
        harness.appState.notifierPlugin.state = .unknown

        let sent = await recordAndSend(rig, in: harness)

        XCTAssertTrue(sent)
        XCTAssertTrue(asked.calls.isEmpty, "nothing says this Hermes can")
        XCTAssertEqual(harness.transport.prompts.count, 1)
        XCTAssertEqual(rig.recorder.phase, .idle)
        XCTAssertTrue(rig.store.messages().isEmpty)
    }

    func testASentMessageWhoseIdCameToNameAnotherChatIsKeptNotSent() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)
        let take = rig.recorder.take

        let gate = Gate()
        harness.transport.uploadGate = gate
        harness.appState.activeSessionId = "chat-b"
        let send = Task { await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder) }
        try await waitUntil { harness.transport.uploads == ["chat-a"] }
        // A read-back hands chat A's runtime id to another chat meanwhile.
        harness.appState.sessions = [
            SessionSummary(
                id: "chat-c", storedSessionId: nil, alternateIds: ["chat-a"], title: "chat-c", model: "Hermes",
                updatedLabel: "now", profile: "default", source: .chat, isActive: false, isArchived: false, lineageRootId: nil
            )
        ] + harness.appState.sessions.filter { $0.id != "chat-a" }
        gate.open()
        let sent = await send.value

        XCTAssertFalse(sent)
        XCTAssertTrue(harness.transport.prompts.isEmpty, "nothing goes to the chat that now has the id")
        let kept = try XCTUnwrap(rig.store.messages().first, "kept for its own chat")
        XCTAssertEqual(kept.sessionID, "chat-a")
        XCTAssertFalse(kept.sendStarted, "stopped before its send started")
        rig.store.remove(audioAt: rig.store.audioURL(kept.fileName))
    }

    func testASentMessageWhoseAudioCouldNotGoUpSaysItWasNotSent() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)
        let take = rig.recorder.take

        harness.transport.refusesUploads = true
        harness.appState.activeSessionId = "chat-b"
        let sent = await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)

        XCTAssertFalse(sent)
        XCTAssertTrue(harness.transport.prompts.isEmpty)
        XCTAssertEqual(
            harness.appState.errorMessage,
            AppLocalization.string("Your voice message wasn't sent. It's waiting in the chat you recorded it in.", table: .voice),
            "nothing went, so it doesn't say it may be there"
        )
        let kept = try XCTUnwrap(rig.store.messages().first, "kept for its chat")
        XCTAssertFalse(kept.sendStarted)
        rig.store.remove(audioAt: rig.store.audioURL(kept.fileName))
    }

    func testAMessageThatCouldNotBePreparedOnScreenSaysWhyUnlessItMayAlreadyHaveGone() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)
        let stopped = await rig.recorder.stop()
        let recording = try XCTUnwrap(stopped)
        // Its audio gone, so its copy for the send fails.
        try FileManager.default.removeItem(at: recording.url)

        let sent = await harness.appState.sendRecordedVoiceMessage(recorder: rig.recorder)
        XCTAssertFalse(sent)
        XCTAssertTrue(harness.transport.prompts.isEmpty)
        XCTAssertEqual(
            rig.recorder.errorMessage,
            AppLocalization.string("Couldn't prepare the voice message.", table: .voice),
            "nothing of it went, so it says why"
        )

        // An earlier send of it had started: it may be in the chat, and
        // that warning stays over the reason this try stopped for.
        rig.recorder.noteSendStarted(of: recording)
        rig.recorder.errorMessage = nil
        let sentAgain = await harness.appState.sendRecordedVoiceMessage(recorder: rig.recorder)
        XCTAssertFalse(sentAgain)
        XCTAssertEqual(rig.recorder.errorMessage, VoiceMessageRecorder.mayAlreadyBeInTheChatNote)
        rig.store.remove(audioAt: recording.url)
    }

    /// A send that fails once it started, its chat still on screen, says it
    /// may already be in the chat rather than to try again: the request may
    /// have reached Hermes with only its answer lost (issue 4318).
    func testBusyAfterALostVoiceReceiptKeepsTheRecordingWithoutReplay() async throws {
        let rig = Rig()
        defer { rig.recorder.cancel() }
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.feed(seconds: 1)
        let stopped = await rig.recorder.stop()
        let recording = try XCTUnwrap(stopped)
        let socket = ClarifyFakeSocket()
        let transport = ClarifyFakeTransport()
        transport.nextSocket = { socket }
        socket.refusesEveryRequest = true
        let connection = try XCTUnwrap(harness.appState.connection)
        let client = HermesClient(connection: connection, profile: "default", transportFactory: { transport })
        harness.appState.client = client
        let connect = Task { try await client.connect() }
        transport.open(socket)
        try await connect.value
        defer { client.disconnect() }
        harness.transport.busyAfterDrop = true
        let sent = await harness.appState.sendRecordedVoiceMessage(recorder: rig.recorder)
        XCTAssertFalse(sent)
        XCTAssertEqual(harness.transport.attempts, 1)
        XCTAssertEqual(harness.transport.busyProbes, 1)
        XCTAssertEqual(rig.recorder.errorMessage, VoiceMessageRecorder.mayAlreadyBeInTheChatNote)
        XCTAssertEqual(rig.recorder.recording?.url, recording.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.url.path))
        let reopened = KeptVoiceMessageStore(directory: rig.store.directory)
        let saved = try XCTUnwrap(reopened.messages().first)
        XCTAssertEqual(saved.fileName, recording.url.lastPathComponent)
        XCTAssertTrue(saved.sendStarted)
    }

    func testASendThatFailsOnScreenAfterItStartedSaysItMayAlreadyBeThere() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)
        let take = rig.recorder.take

        harness.transport.refusesPrompts = true
        let sent = await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)

        XCTAssertFalse(sent)
        XCTAssertEqual(rig.recorder.errorMessage, VoiceMessageRecorder.mayAlreadyBeInTheChatNote)
        rig.recorder.cancel()
    }

    func testASentMessageThatCouldNotReachItsChatWaitsThereForTheNextSend() async throws {
        let rig = Rig()
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.recorder.isHeld = true
        rig.recorder.lock()
        rig.feed(seconds: 1)
        let take = rig.recorder.take

        harness.transport.refusesPrompts = true
        harness.appState.activeSessionId = "chat-b"
        let sent = await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder)

        XCTAssertFalse(sent)
        XCTAssertTrue(harness.transport.prompts.isEmpty, "nothing went anywhere")
        XCTAssertEqual(rig.recorder.phase, .idle, "chat B's composer isn't given chat A's message")
        XCTAssertEqual(
            harness.appState.errorMessage,
            AppLocalization.string("Conduit couldn't confirm your voice message went. It's waiting in the chat you recorded it in.", table: .voice),
            "its send had started, so it may be there"
        )
        let kept = try XCTUnwrap(rig.store.messages().first, "kept for its chat")
        XCTAssertEqual(kept.sessionID, "chat-a")
        XCTAssertTrue(kept.sendStarted, "its send was handed over, so it may be there")

        // Back in chat A: it comes back, ready to send.
        rig.recorder.errorMessage = nil
        harness.appState.activeSessionId = "chat-a"
        harness.appState.restoreKeptVoiceMessage(recorder: rig.recorder)
        XCTAssertEqual(rig.recorder.phase, .recorded)
        XCTAssertEqual(rig.recorder.sessionID, "chat-a")
        rig.recorder.cancel()
    }

    // MARK: - Late answers

    func testALateReleaseNeverSendsTheRecordingThatReplacedIt() async throws {
        let gate = Gate()
        let rig = Rig(makeRecognizerGate: gate)
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        let firstStart = Task { await harness.appState.startVoiceMessage(recorder: rig.recorder) }
        try await waitUntil { rig.recorder.phase == .starting }
        let firstTake = rig.recorder.take
        // Let go while the first start is still coming up...
        let release = Task { await harness.appState.sendVoiceMessageWhenStopped(take: firstTake, recorder: rig.recorder) }
        try await Task.sleep(for: .milliseconds(100))
        // ...then throw it away and start another at once (the same turn,
        // so the release's next look finds the new one coming up), before
        // the first's start answers.
        rig.recorder.cancel()
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        XCTAssertEqual(rig.recorder.phase, .recording)
        rig.feed(seconds: 2)
        gate.open()
        await firstStart.value

        let sent = await release.value

        XCTAssertFalse(sent)
        XCTAssertTrue(harness.transport.prompts.isEmpty, "the newer recording isn't sent by the old release")
        XCTAssertEqual(rig.recorder.phase, .recording, "nor stopped")
        rig.recorder.cancel()
    }

    func testASendWhoseStartNeverCameUpIsThrownAwayOnceAnotherChatIsOpen() async throws {
        let gate = Gate()
        let rig = Rig(makeRecognizerGate: gate)
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        let start = Task { await harness.appState.startVoiceMessage(recorder: rig.recorder) }
        try await waitUntil { rig.recorder.phase == .starting }
        let take = rig.recorder.take
        let send = Task {
            await harness.appState.sendVoiceMessageWhenStopped(take: take, recorder: rig.recorder, startWait: .milliseconds(200))
        }
        try await Task.sleep(for: .milliseconds(50))
        openChat("chat-b", in: harness)

        let sent = await send.value
        gate.open()
        await start.value

        XCTAssertFalse(sent)
        XCTAssertEqual(rig.recorder.phase, .idle, "never records for a chat that's gone")
        XCTAssertEqual(rig.source.starts, 0)
        XCTAssertTrue(harness.transport.prompts.isEmpty)
    }

    func testAStartThatAnswersAfterItsCancelDoesNotBringTheRecorderBack() async throws {
        let gate = Gate()
        let rig = Rig(makeRecognizerGate: gate)
        let start = Task { await rig.recorder.start(sessionID: "chat-a") }
        try await waitUntil { rig.recorder.phase == .starting }

        rig.recorder.cancel()
        gate.open()
        await start.value

        XCTAssertEqual(rig.recorder.phase, .idle)
        XCTAssertEqual(rig.source.starts, 0, "no capture starts for a cancelled recording")
        XCTAssertNil(rig.recorder.errorMessage)
    }

    // MARK: - Kept until sent (issue 4223)

    func testAStoppedRecordingIsKeptForItsChatUntilItIsThrownAway() async throws {
        let rig = Rig()
        let key = ComposerDraftKey(dashboard: UUID(), profile: "default", sessionID: "durable-a")
        await rig.recorder.start(sessionID: "chat-a", keptAs: key)
        rig.feed(seconds: 2)
        let stopped = await rig.recorder.stop()
        let recording = try XCTUnwrap(stopped)

        let kept = try XCTUnwrap(rig.store.messages().first, "kept as it stops")
        XCTAssertEqual(kept.fileName, recording.url.lastPathComponent)
        XCTAssertEqual(kept.dashboard, key.dashboard)
        XCTAssertEqual(kept.sessionID, "durable-a", "by the chat's durable id")
        XCTAssertEqual(kept.transcript, recording.transcript)
        XCTAssertTrue(kept.wordsSettled)
        XCTAssertEqual(kept.heardItAll, true)
        XCTAssertFalse(kept.sendStarted)

        rig.recorder.noteSendStarted()
        XCTAssertEqual(rig.store.messages().first?.sendStarted, true)

        rig.recorder.cancel()
        XCTAssertTrue(rig.store.messages().isEmpty, "thrown away (or sent): gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.url.path))
    }

    func testLeavingTheChatKeepsAMessageWhoseSendHadStartedAndDropsOneThatHadNot() async throws {
        let rig = Rig()
        let key = ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "a")
        await rig.recorder.start(sessionID: "chat-a", keptAs: key)
        rig.feed(seconds: 2)
        let firstStopped = await rig.recorder.stop()
        let first = try XCTUnwrap(firstStopped)
        rig.recorder.leaveChat()
        XCTAssertEqual(rig.recorder.phase, .idle)
        XCTAssertTrue(rig.store.messages().isEmpty, "never sent: dropped with the chat")
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))

        await rig.recorder.start(sessionID: "chat-a", keptAs: key)
        rig.feed(seconds: 2)
        let secondStopped = await rig.recorder.stop()
        let second = try XCTUnwrap(secondStopped)
        rig.recorder.noteSendStarted()
        rig.recorder.leaveChat()
        XCTAssertEqual(rig.recorder.phase, .idle, "the recorder is free")
        XCTAssertEqual(rig.store.messages().first?.fileName, second.url.lastPathComponent,
                       "its send started, so it may be there: kept for its chat")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
        rig.store.remove(audioAt: second.url)
    }

    func testAKeptMessageComesBackReadyToSendWithWhyItIsThere() async throws {
        let rig = Rig()
        let key = ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "durable-a")
        await rig.recorder.start(sessionID: "chat-a", keptAs: key)
        rig.feed(seconds: 2)
        let stopped = await rig.recorder.stop()
        let recording = try XCTUnwrap(stopped)
        let kept = try XCTUnwrap(rig.store.messages().first)

        // As after a relaunch: a new recorder over the same folder.
        let restored = VoiceMessageRecorder(source: { _ in TestVoiceSource() }, authorize: { true }, keptStore: rig.store)
        XCTAssertTrue(restored.restore(kept, sessionID: "chat-a-runtime"))
        XCTAssertEqual(restored.phase, .recorded, "ready to preview and send, never sent on its own")
        XCTAssertEqual(restored.sessionID, "chat-a-runtime")
        XCTAssertEqual(restored.recording?.url, recording.url)
        XCTAssertEqual(restored.recording?.transcript, recording.transcript)
        XCTAssertNotNil(restored.errorMessage, "it says why it is there")
        XCTAssertFalse(restored.restore(kept, sessionID: "chat-a-runtime"), "once")

        restored.noteSendStarted()
        XCTAssertNil(restored.errorMessage, "the note goes as it is sent")
        restored.cancel()
        XCTAssertTrue(rig.store.messages().isEmpty)
    }

    func testAKeptMessageWhoseSendHadStartedSaysItMayAlreadyBeInTheChat() async throws {
        let rig = Rig()
        await rig.recorder.start(sessionID: "chat-a", keptAs: ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "a"))
        rig.feed(seconds: 2)
        _ = await rig.recorder.stop()
        rig.recorder.noteSendStarted()
        let kept = try XCTUnwrap(rig.store.messages().first)
        let notSent = try XCTUnwrap(rig.store.messages().first.map { message -> KeptVoiceMessage in
            var copy = message
            copy.sendStarted = false
            return copy
        })

        let restored = VoiceMessageRecorder(source: { _ in TestVoiceSource() }, authorize: { true }, keptStore: rig.store)
        restored.restore(kept, sessionID: "chat-a")
        let other = VoiceMessageRecorder(source: { _ in TestVoiceSource() }, authorize: { true }, keptStore: rig.store)
        other.restore(notSent, sessionID: "chat-a")
        XCTAssertNotEqual(restored.errorMessage, other.errorMessage, "a send that started may have landed")
        rig.recorder.cancel()
    }

    func testASignOutThrowsAwayTheRecorderMessageKeptForThatDashboardOnly() async throws {
        let rig = Rig()
        let dashboard = UUID()
        await rig.recorder.start(sessionID: "chat-a", keptAs: ComposerDraftKey(dashboard: dashboard, profile: "default", sessionID: "a"))
        rig.feed(seconds: 2)
        let stopped = await rig.recorder.stop()
        let recording = try XCTUnwrap(stopped)

        rig.recorder.forgetKept(ofDashboard: UUID())
        XCTAssertEqual(rig.recorder.phase, .recorded, "another dashboard's sign-out leaves it")

        rig.recorder.forgetKept(ofDashboard: dashboard)
        XCTAssertEqual(rig.recorder.phase, .idle)
        XCTAssertTrue(rig.store.messages().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.url.path))
    }

    func testOnlyTheChatOnScreenGetsItsKeptMessageBack() async throws {
        let suite = "VoiceMessageLockTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        appState.activeProfile = "default"
        let rig = Rig()
        let screen = appState.activeDashboardID
        func keep(_ name: String, dashboard: UUID?, profile: String, sessionID: String) throws {
            try Data([1, 2, 3]).write(to: rig.store.audioURL(name))
            rig.store.save(KeptVoiceMessage(
                fileName: name, dashboard: dashboard, profile: profile, sessionID: sessionID,
                duration: 2, transcript: name, wordsSettled: true, sendStarted: false, recordedAt: Date()
            ))
        }
        _ = rig.store.prepareDirectory()
        try keep("other-dashboard.m4a", dashboard: UUID(), profile: "default", sessionID: "chat-a")
        try keep("other-profile.m4a", dashboard: screen, profile: "work", sessionID: "chat-a")
        try keep("other-chat.m4a", dashboard: screen, profile: "default", sessionID: "chat-b")

        appState.activeSessionId = "chat-a"
        appState.restoreKeptVoiceMessage(recorder: rig.recorder, store: rig.store)
        XCTAssertEqual(rig.recorder.phase, .idle, "another dashboard's, profile's or chat's message stays where it is")

        try keep("this-chat.m4a", dashboard: screen, profile: "default", sessionID: "chat-a")
        appState.restoreKeptVoiceMessage(recorder: rig.recorder, store: rig.store)
        XCTAssertEqual(rig.recorder.phase, .recorded)
        XCTAssertEqual(rig.recorder.recording?.url.lastPathComponent, "this-chat.m4a")
        XCTAssertEqual(rig.recorder.sessionID, "chat-a")

        // Already showing one: another chat's isn't swapped in.
        appState.activeSessionId = "chat-b"
        appState.restoreKeptVoiceMessage(recorder: rig.recorder, store: rig.store)
        XCTAssertEqual(rig.recorder.recording?.url.lastPathComponent, "this-chat.m4a")

        // Leaving the server it was kept for throws it away, the recorder's too.
        appState.forgetKeptVoiceMessages(ofDashboard: screen, recorder: rig.recorder, store: rig.store)
        XCTAssertEqual(rig.recorder.phase, .idle)
        XCTAssertEqual(rig.store.messages().map(\.fileName), ["other-dashboard.m4a"])
    }

    /// Earlier builds called the words settled after a recognizer that failed
    /// too, so a message they kept goes with its audio.
    func testAMessageKeptByAnEarlierBuildDoesNotCountItsWordsAsWhole() throws {
        let rig = Rig()
        _ = rig.store.prepareDirectory()
        func message(_ name: String, heardItAll: Bool?) throws -> KeptVoiceMessage {
            try Data([1, 2, 3]).write(to: rig.store.audioURL(name))
            return KeptVoiceMessage(
                fileName: name, dashboard: nil, profile: "default", sessionID: "chat-a",
                duration: 2, transcript: "half of", wordsSettled: true, sendStarted: false,
                recordedAt: Date(), heardItAll: heardItAll
            )
        }

        XCTAssertTrue(rig.recorder.restore(try message("earlier.m4a", heardItAll: nil), sessionID: "chat-a"))
        XCTAssertEqual(rig.recorder.recording?.transcriptIsComplete, false)
        rig.recorder.cancel()

        XCTAssertTrue(rig.recorder.restore(try message("now.m4a", heardItAll: true), sessionID: "chat-a"))
        XCTAssertEqual(rig.recorder.recording?.transcriptIsComplete, true)
        rig.recorder.cancel()
    }

    func testARecordingWithNoChatToKeepItForIsNotDescribed() async {
        let rig = Rig()
        await rig.recorder.start(sessionID: "chat-a")
        rig.feed(seconds: 2)
        _ = await rig.recorder.stop()
        XCTAssertTrue(rig.store.messages().isEmpty)
        rig.recorder.cancel()
    }

    func testSendVoiceMessageWhenStoppedExitsPromptlyOnCancellationWhileStarting() async throws {
        let gate = Gate()
        let rig = Rig(makeRecognizerGate: gate)
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        let startTask = Task { await harness.appState.startVoiceMessage(recorder: rig.recorder) }
        try await waitUntil { rig.recorder.phase == .starting }
        let take = rig.recorder.take

        let sendTask = Task {
            await harness.appState.sendVoiceMessageWhenStopped(
                take: take,
                recorder: rig.recorder,
                startWait: .seconds(10)
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        let start = ContinuousClock.now
        sendTask.cancel()
        let sent = await sendTask.value
        let elapsed = ContinuousClock.now - start

        XCTAssertFalse(sent)
        XCTAssertLessThan(elapsed, .seconds(2), "cancellation must unwind promptly instead of spinning until startWait")
        gate.open()
        await startTask.value
        rig.recorder.cancel()
    }

    func testSendVoiceMessageWhenStoppedRespectsFinishWaitDeadlineAndCancellation() async throws {
        let rig = Rig(hangsOnStop: true)
        let harness = makeHarness()
        openChat("chat-a", in: harness)
        await harness.appState.startVoiceMessage(recorder: rig.recorder)
        rig.feed(seconds: 1)
        let take = rig.recorder.take
        let stopTask = Task { _ = await rig.recorder.stop() }
        try await waitUntil { rig.recorder.phase == .finishing }

        let deadlineStart = ContinuousClock.now
        let timedOut = await harness.appState.sendVoiceMessageWhenStopped(
            take: take,
            recorder: rig.recorder,
            finishWait: .milliseconds(120)
        )
        let deadlineElapsed = ContinuousClock.now - deadlineStart
        XCTAssertFalse(timedOut)
        XCTAssertLessThan(deadlineElapsed, .seconds(2), "finishing loop must respect finite finishWait deadline")

        let cancelTask = Task {
            await harness.appState.sendVoiceMessageWhenStopped(
                take: take,
                recorder: rig.recorder,
                finishWait: .seconds(10)
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        let cancelStart = ContinuousClock.now
        cancelTask.cancel()
        let cancelled = await cancelTask.value
        let cancelElapsed = ContinuousClock.now - cancelStart
        XCTAssertFalse(cancelled)
        XCTAssertLessThan(cancelElapsed, .seconds(2), "cancellation in finishing loop must exit immediately")

        rig.recorder.cancel()
        await stopTask.value
    }

    // MARK: - Harness

    @MainActor
    private final class Rig {
        let clock = TestClock()
        let source = TestVoiceSource()
        let recorder: VoiceMessageRecorder
        /// This rig's own folder for the recordings and their descriptions.
        let store = KeptVoiceMessageStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("VoiceMessages-\(UUID().uuidString)", isDirectory: true)
        )

        init(makeRecognizerGate: Gate? = nil, hangsOnStop: Bool = false, hearsWords: Bool = true, fails: FailingRecognizer.Moment? = nil) {
            let source = source
            let clock = clock
            var recognizerGate = makeRecognizerGate
            recorder = VoiceMessageRecorder(
                source: { _ in source },
                authorize: { true },
                makeRecognizer: { _, _, _ in
                    // Only the first start waits.
                    let gate = recognizerGate
                    recognizerGate = nil
                    await gate?.wait()
                    if let fails { return FailingRecognizer(fails) }
                    return hangsOnStop ? HangingStopRecognizer() : FrameCountingRecognizer(hearsWords: hearsWords)
                },
                now: { clock.now },
                keptStore: store
            )
        }

        /// `seconds` of audio, and the clock moves with it.
        func feed(seconds: TimeInterval) {
            source.emit(seconds: seconds)
            clock.advance(seconds)
        }

        func newestVoiceMessageFile() -> URL? {
            let files = ((try? FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .filter { $0.pathExtension == "m4a" }
            return files.max {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a < b
            }
        }
    }

    private typealias Harness = (appState: AppState, transport: TestTransport)

    private func makeHarness() -> Harness {
        let defaults = makeScratchDefaults("VoiceMessageLockTests")
        let transport = TestTransport()
        var operations = ChatResumeLifecycleOperations(
            sendPrompt: { _, sessionID, text in
                transport.attempts += 1
                if transport.busyAfterDrop { throw HermesError.timeout("prompt.submit") }
                if transport.refusesPrompts { throw URLError(.networkConnectionLost) }
                transport.prompts.append((sessionID, text))
                return .accepted
            }
        )
        operations.probeActiveSessions = { _ in
            guard transport.busyAfterDrop else { return [] }
            transport.busyProbes += 1
            return [LiveSessionStatus(runtimeSessionId: "chat-a", storedSessionId: "chat-a", status: "working")]
        }
        operations.sendQueuedPrompt = { _, sessionID, text in
            transport.queuedPrompts.append(sessionID)
            transport.prompts.append((sessionID, text))
            return .accepted
        }
        operations.steer = { _, _, text in transport.steers.append(text) }
        operations.uploadAttachment = { _, sessionID, _ in
            if transport.refusesUploads { throw URLError(.networkConnectionLost) }
            transport.uploads.append(sessionID)
            await transport.uploadGate?.wait()
            return "@file:/test/voice.m4a"
        }
        let appState = AppState(
            defaults: defaults,
            chatResumeCoordinator: ChatResumeCoordinator(store: ChatResumeStore(defaults: defaults)),
            recoverySequence: ChatResumeRecoverySequence(),
            loadSavedConnection: false,
            dashboardRegistry: nil,
            clearSessionPresentationCache: {},
            chatResumeLifecycleOperations: operations,
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        return (appState, transport)
    }

    private func openChat(_ id: String, in harness: Harness) {
        let connection = HermesConnection(baseUrl: "https://one.example", ticket: "ticket")
        harness.appState.connection = connection
        harness.appState.client = HermesClient(connection: connection, profile: "default")
        harness.appState.sessions = ["chat-a", "chat-b"].map {
            SessionSummary(
                id: $0,
                storedSessionId: nil,
                alternateIds: [],
                title: $0,
                model: "Hermes",
                updatedLabel: "now",
                profile: "default",
                source: .chat,
                isActive: false,
                isArchived: false,
                lineageRootId: nil
            )
        }
        harness.appState.activeSessionId = id
    }

    private func waitUntil(timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() {
            guard clock.now < deadline else {
                XCTFail("timed out waiting")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

// MARK: - Test doubles

@MainActor
private final class TestTransport {
    var uploads: [String] = []
    var prompts: [(session: String, text: String)] = []
    /// The sessions prompts went to queued behind a running reply.
    var queuedPrompts: [String] = []
    /// The words a running reply took in.
    var steers: [String] = []
    /// Hermes refuses every prompt, as a dropped connection would.
    var refusesPrompts = false
    var busyAfterDrop = false
    var attempts = 0
    var busyProbes = 0
    /// Every upload fails, before any prompt goes.
    var refusesUploads = false
    /// Holds each upload, once it is asked for, until it opens.
    var uploadGate: Gate?
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000_000)
    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func advance(_ seconds: TimeInterval) {
        lock.lock(); value += seconds; lock.unlock()
    }
}

/// A one-shot gate a start waits on, opened by the test.
@MainActor
private final class Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let waiting = waiters
        waiters = []
        waiting.forEach { $0.resume() }
    }
}

/// Audio the test feeds by hand, 48 kHz mono. It counts what the recorder
/// asks of it, and keeps delivering if told to (a straggler after Pause).
@MainActor
private final class TestVoiceSource: VoiceMessageAudioSource {
    let usesMicrophone = false
    let engine: AVAudioEngine? = nil
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private var deliver: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private(set) var starts = 0
    private(set) var pauses = 0
    private(set) var resumes = 0
    private(set) var stops = 0

    func start(deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioFormat {
        starts += 1
        self.deliver = deliver
        return format
    }

    func pause() { pauses += 1 }
    func resume() throws { resumes += 1 }
    func stop() {
        stops += 1
        deliver = nil
    }

    func emit(seconds: TimeInterval) {
        guard let deliver else { return }
        var remaining = AVAudioFrameCount(seconds * format.sampleRate)
        while remaining > 0 {
            let frames = min(remaining, 1_600)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            let channel = buffer.floatChannelData![0]
            for index in 0..<Int(frames) { channel[index] = 0.2 * sin(Float(index) * 0.13) }
            deliver(buffer)
            remaining -= frames
        }
    }
}

/// Words that say how much audio the recognizer heard.
@MainActor
private final class FrameCountingRecognizer: DictationRecognizer {
    let settleTimeout: Duration = .seconds(2)
    let holdsWordsWhileSettling = false
    private var input: CountingInput?
    private var onUpdate: (@MainActor (DictationUpdate) -> Void)?
    /// False for a recording nothing was made out in.
    private let hearsWords: Bool

    init(hearsWords: Bool = true) {
        self.hearsWords = hearsWords
    }

    func begin(format: AVAudioFormat, onUpdate: @escaping @MainActor (DictationUpdate) -> Void) throws -> any DictationAudioInput {
        let input = CountingInput()
        self.input = input
        self.onUpdate = onUpdate
        return input
    }

    func endAudio() {
        let frames = input?.frames ?? 0
        // Later, as a real recognizer's last words come.
        guard let onUpdate else { return }
        let words = hearsWords ? "heard \(frames) frames" : ""
        Task { @MainActor in onUpdate(.text(words, isFinal: true)) }
    }

    func cancel() {
        onUpdate = nil
        input = nil
    }
}

/// Hears a few words, then fails: while the recording goes on, or as it
/// settles its last words.
@MainActor
private final class FailingRecognizer: DictationRecognizer {
    let settleTimeout: Duration = .seconds(2)
    let holdsWordsWhileSettling = false
    enum Moment: CaseIterable { case recording, settling }
    private let moment: Moment
    private var onUpdate: (@MainActor (DictationUpdate) -> Void)?

    init(_ moment: Moment) {
        self.moment = moment
    }

    func begin(format: AVAudioFormat, onUpdate: @escaping @MainActor (DictationUpdate) -> Void) throws -> any DictationAudioInput {
        self.onUpdate = onUpdate
        if moment == .recording { fail(with: .failed("gone")) }
        return CountingInput()
    }

    func endAudio() {
        if moment == .settling { fail(with: .cutShort) }
    }

    func cancel() {}

    private func fail(with end: DictationUpdate) {
        guard let onUpdate else { return }
        Task { @MainActor in
            onUpdate(.text("only the start", isFinal: false))
            onUpdate(end)
        }
    }
}

/// Never finishes settling on `endAudio()`, holding `phase == .finishing`
/// so tests can verify the finite deadline and cancellation exit.
@MainActor
private final class HangingStopRecognizer: DictationRecognizer {
    let settleTimeout: Duration = .seconds(30)
    let holdsWordsWhileSettling = false

    func begin(format: AVAudioFormat, onUpdate: @escaping @MainActor (DictationUpdate) -> Void) throws -> any DictationAudioInput {
        CountingInput()
    }

    func endAudio() {}
    func cancel() {}
}

private final class CountingInput: DictationAudioInput, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var frames: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); count += Int(buffer.frameLength); lock.unlock()
    }
    func end() {}
}