import XCTest
@testable import Conduit

extension GuestAccessTests {
    /// Silence restarts, and words end after the pause that follows them, a
    /// change of microphone or not (issue 5204).
    func testClassicUtteranceEndsAfterWordsAndRestartsOnSilence() {
        let start = Date(timeIntervalSince1970: 1_000)
        var quiet = GuestUtterance(at: start)
        XCTAssertEqual(quiet.heard(0.001, at: start.addingTimeInterval(11)), .listening)
        XCTAssertEqual(quiet.heard(0.001, at: start.addingTimeInterval(12)), .idle)
        XCTAssertEqual(quiet.heard(0.001, at: start.addingTimeInterval(23)), .listening)
        XCTAssertEqual(quiet.heard(0.001, at: start.addingTimeInterval(24)), .idle)
        // A new microphone has its own wait.
        quiet.routeChanged(at: start.addingTimeInterval(30))
        XCTAssertEqual(quiet.heard(0.001, at: start.addingTimeInterval(41)), .listening)
        XCTAssertEqual(quiet.heard(0.001, at: start.addingTimeInterval(42)), .idle)

        for changesRoute in [false, true] {
            var spoken = GuestUtterance(at: start)
            XCTAssertEqual(spoken.heard(0.2, at: start.addingTimeInterval(1)), .listening)
            if changesRoute { spoken.routeChanged(at: start.addingTimeInterval(1.5)) }
            XCTAssertEqual(spoken.heard(0.001, at: start.addingTimeInterval(2)), .listening)
            XCTAssertEqual(spoken.heard(0.001, at: start.addingTimeInterval(2.3)), .finished, "route: \(changesRoute)")
        }
    }

    /// A guest reading aloud has as long as the owner does.
    func testClassicUtteranceLastsWhileTheGuestKeepsTalking() {
        let start = Date(timeIntervalSince1970: 1_000)
        var spoken = GuestUtterance(at: start)
        for half in 0..<600 {
            XCTAssertEqual(spoken.heard(half.isMultiple(of: 2) ? 0.1 : 0.4, at: start.addingTimeInterval(Double(half) / 2)), .listening)
        }
        XCTAssertEqual(spoken.heard(0.4, at: start.addingTimeInterval(300)), .finished)
    }

    @MainActor
    func testClassicUsesCurrentGrantAndOnlyFinalReply() async throws {
        let marker = String(repeating: "a", count: 64)
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.bots" {
                return Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]),
                                             "classic": .string(marker)]))
            }
            guard opened.kind == "guest.classic", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_new_1")]))
                + [("guest.stream", .obj(["turn": turn, "n": .int(0), "items": .array([.obj(["t": .string("delta"), "text": .string("partial")])])])),
                   ("guest.done", .obj(["turn": turn, "n": .int(1), "part": .int(0), "parts": .int(1), "text": .string("Hello"), "usage": .obj([:])]))]
        })
        session.start()
        defer { session.stop() }
        let bot = GuestBot(id: "furina", name: "Furina")
        let model = GuestChatModel(session: session, bot: bot, chat: nil)
        let binding = try await session.classicGrant(bot: bot.id)
        let reply = try await model.classicReply("Dinner?", marker: binding)
        XCTAssertEqual(reply, "Hello")
        XCTAssertEqual(model.chat, "c_new_1")
        XCTAssertEqual(mailbox.sent.first?.opened.body["classic_bot"]?.string, bot.id)
        let body = try XCTUnwrap(mailbox.sent.last?.opened.body)
        XCTAssertEqual(body["classic"]?.string, marker)
        XCTAssertEqual(body["text"]?.string, "Dinner?")
        XCTAssertNil(body["voice"])
        XCTAssertNil(body["files"])
    }

    @MainActor
    func testClassicStoppedTurnSkipsReadbackAndKeepsTheChat() async throws {
        let (session, _, _, _) = try sessionFixture(respond: { opened in
            guard opened.kind == "guest.classic", let turn = opened.body["turn"] else { return [] }
            return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_stopped")]))
                + [("guest.failed", .obj(["turn": turn, "n": .int(0), "code": .string("stopped")]))]
        })
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: nil)
        let reply = try await model.classicReply("Dinner?", marker: String(repeating: "a", count: 64))
        XCTAssertTrue(reply.isEmpty)
        XCTAssertEqual(model.chat, "c_stopped")
        XCTAssertNil(model.runningTurn)
    }

    @MainActor
    func testClassicNeedsGuestCredentialsBeforePosting() async throws {
        var access = try Self.access()
        access.sendToken = nil
        let (session, mailbox, _, _) = try sessionFixture(access: access)
        session.start()
        defer { session.stop() }
        do {
            _ = try await session.classicGrant(bot: "furina")
            XCTFail("A dashboard must not substitute for a missing guest token")
        } catch let error as GuestRequestError { XCTAssertEqual(error.code, "revoked") }
        XCTAssertTrue(mailbox.sent.isEmpty)
    }

    @MainActor
    func testClassicCannotUseCachedBotOnOldOrRemovedGrant() async throws {
        for present in [true, false] {
            let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
                let bot = GuestJSON.obj(["id": .string("furina"), "name": .string("Furina")])
                return Self.ok(opened, present ? .obj(["bots": .array([bot])]) :
                    .obj(["bots": .array([]), "classic": .string(String(repeating: "b", count: 64))]))
            })
            session.start()
            defer { session.stop() }
            do {
                _ = try await session.classicGrant(bot: "furina")
                XCTFail("A missing grant or unsupported host must not admit a call")
            } catch let error as GuestRequestError { XCTAssertEqual(error.code, "unavailable") }
            XCTAssertEqual(mailbox.sent.map { $0.opened.kind }, ["guest.bots"])
        }
    }

    /// What the owner's host does with a call's turn.
    enum ClassicOutcome { case reply(String), stopped, failed, refused, silent }

    @MainActor
    private func classicCall(_ outcome: ClassicOutcome, words: String = "Dinner?", cut: Bool = false, audio: VoiceAudioSessionCoordinator? = nil,
                             while body: (GuestClassicCall, ClassicCallParts, GuestFakeOwnerMailbox) async throws -> Void) async throws {
        let marker = String(repeating: "a", count: 64)
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            if opened.kind == "guest.bots" {
                return Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]),
                                             "classic": .string(marker)]))
            }
            guard opened.kind == "guest.classic", let turn = opened.body["turn"] else { return [] }
            let taken = Self.ok(opened, .obj(["turn": turn, "chat": .string("c_call")]))
            switch outcome {
            case .reply(let text):
                return taken + [("guest.done", .obj(["turn": turn, "n": .int(0), "part": .int(0), "parts": .int(1),
                                                     "text": .string(text), "usage": .obj([:])]))]
            case .stopped, .failed:
                let code = if case .stopped = outcome { "stopped" } else { "bot_failed" }
                return taken + [("guest.failed", .obj(["turn": turn, "n": .int(0), "code": .string(code)]))]
            case .silent: return taken
            case .refused:
                return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("busy")]))]
            }
        })
        session.start()
        defer { session.stop() }
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina"), chat: nil)
        let parts = ClassicCallParts(words: words, cut: cut)
        parts.session = session
        let call = GuestClassicCall(makeCapture: { parts.capture() }, recognition: parts.recognition,
                                    makeSynthesizer: { parts.voice }, playback: parts.playback,
                                    audio: audio ?? VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession()))
        defer { call.end() }
        call.start(model)
        try await waitUntil { call.phase == .listening }
        XCTAssertEqual(parts.captures.count, 1)
        try await body(call, parts, mailbox)
    }

    /// The reply is read, then the microphone opens again; a new microphone partway keeps the words.
    @MainActor
    func testClassicCallReadsTheReplyAndListensAgain() async throws {
        // The last: playback that lost its engine, which isn't a failed call either.
        for (cut, silent, lost) in [(false, false, false), (true, false, false), (true, true, false), (false, false, true)] {
            try await classicCall(.reply("Hello"), cut: cut) { call, parts, mailbox in
                parts.voice.silent = silent
                parts.playback.losesEngine = lost
                parts.speak(changingMicrophone: true)
                try await self.waitUntil { parts.captures.count == 2 && call.phase == .listening }
                XCTAssertEqual(parts.voice.spoken, ["Hello"])
                XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.classic" }.count, 1)
                // A voice that went quiet before its end, or before a sound, is said, not passed over (issue 5204).
                XCTAssertEqual(call.readbackCut, cut || lost)
            }
        }
    }

    /// A stopped turn, an empty reply and a sound with no words in it say nothing and go back to listening.
    @MainActor
    func testClassicCallListensAgainWithNothingToRead() async throws {
        let cases: [(ClassicOutcome, String, Int)] = [(.stopped, "Dinner?", 1), (.reply(""), "Dinner?", 1), (.reply("Hello"), "", 0)]
        for (outcome, words, turns) in cases {
            try await classicCall(outcome, words: words) { call, parts, mailbox in
                parts.speak()
                try await self.waitUntil { parts.captures.count == 2 && call.phase == .listening }
                XCTAssertEqual(parts.voice.spoken, [])
                XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.classic" }.count, turns)
                XCTAssertFalse(call.readbackCut)
            }
        }
    }

    /// Asking to hang up ends the call and is never a message; words that only hold it are one.
    @MainActor
    func testClassicCallHangsUpWhenAskedAndSendsNothing() async throws {
        for (words, ends) in [("Hang up.", true), ("Please end the call", true), ("Hang up the laundry", false), ("Don't hang up", false)] {
            try await classicCall(.reply("Hello"), words: words) { call, parts, mailbox in
                parts.speak()
                if ends {
                    try await self.waitUntil { call.phase == .ready }
                    XCTAssertEqual(parts.captures.count, 1, words)
                } else {
                    try await self.waitUntil { parts.captures.count == 2 && call.phase == .listening }
                }
                XCTAssertEqual(mailbox.kinds.contains("guest.classic"), !ends, words)
            }
        }
    }

    /// Listening or waiting for the reply, with no microphone then, a call makes way for the owner's own and ends
    /// with its access, by itself; opening its own microphone again isn't another call.
    @MainActor
    func testClassicCallMakesWayAndEndsWithItsAccessInEachPhase() async throws {
        for waits in [false, true] {
            for (ending, reason) in [("own", "replaced"), ("revoke", "revoked"), ("back", "access_changed")] {
                let audio = VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession())
                try await classicCall(.silent, audio: audio) { call, parts, mailbox in
                    XCTAssertTrue(audio.hasGuestCall)
                    if waits {
                        parts.speak()
                        try await self.waitUntil { mailbox.kinds.contains("guest.classic") }
                        XCTAssertEqual(call.phase, .waiting)
                    }
                    switch ending {
                    case "own": audio.release(try audio.acquire(.conversationCapture))
                    case "revoke": try mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
                    default: XCTAssertTrue(parts.session?.update { $0.bots = [] } == true)
                    }
                    try await self.waitUntil { call.phase == .failed }
                    XCTAssertEqual(call.reason, reason, "waits: \(waits)")
                    XCTAssertFalse(audio.hasGuestCall)
                    XCTAssertGreaterThan(parts.captures.last?.stopCount ?? 0, 0)
                    XCTAssertEqual(mailbox.kinds.filter { $0 == "guest.classic" }.count, waits ? 1 : 0)
                }
            }
        }
        let audio = VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession())
        var ended = false
        let claim = try XCTUnwrap(audio.claimGuestCall { ended = true })
        XCTAssertNil(audio.claimGuestCall {}, "one at a time")
        var lease: VoiceAudioLease?
        try audio.keepingGuestCall { lease = try audio.acquire(.conversationCapture) }
        XCTAssertFalse(ended)
        if let lease { audio.release(lease) }
        audio.releaseGuestCall(VoiceAudioLease())
        XCTAssertTrue(audio.hasGuestCall, "another call's end")
        audio.configureForIncomingCall()
        XCTAssertTrue(ended, "a call from Hermes was answered")
        // The owner's Classic call in push-to-talk is on before it takes the microphone.
        let shared = VoiceAudioSessionCoordinator.shared, ownCall = shared.isOwnCallOn
        shared.isOwnCallOn = { false }
        defer { shared.isOwnCallOn = ownCall }
        var gaveWay = false
        let sharedClaim = try XCTUnwrap(shared.claimGuestCall { gaveWay = true })
        defer { shared.releaseGuestCall(sharedClaim) }
        let own = VoiceConversationController(capture: MockCapture(permissionGranted: true), playback: MockPlayback(),
                                              submit: { _ in true }, interrupt: { true })
        own.beginVoiceTurn(sessionID: "own")
        XCTAssertTrue(gaveWay)
        own.endVoiceSession()
        audio.releaseGuestCall(claim)
        XCTAssertFalse(audio.hasGuestCall)
    }

    /// Siri or a phone call taking the microphone isn't a fault of the setup, and the same call can start again.
    @MainActor
    func testAnInterruptedClassicCallSaysOnlyThatItEndedAndCanStartAgain() async throws {
        let audio = VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession())
        try await classicCall(.silent, audio: audio) { call, parts, mailbox in
            let mic = try XCTUnwrap(parts.captures.last)
            mic.emit(.interrupted(generation: mic.captureGeneration))
            try await self.waitUntil { call.phase == .failed }
            XCTAssertEqual(call.reason, "interrupted")
            XCTAssertEqual(GuestClassicCall.overText(call.reason), GuestLiveCall.overText("hung_up", sent: false))
            XCTAssertNotEqual(GuestClassicCall.overText(call.reason), GuestClassicCall.overText("failed"))
            XCTAssertFalse(audio.hasGuestCall)
            XCTAssertFalse(mailbox.kinds.contains("guest.classic"))
        }
    }

    /// The host's refusal or a failed reply points to the chat, which says why; losing the
    /// microphone points to the setup (issue 5204).
    @MainActor
    func testClassicCallSaysWhereItsFailureIsExplained() async throws {
        for outcome in [ClassicOutcome.refused, .failed] {
            try await classicCall(outcome) { call, parts, _ in
                parts.speak()
                try await self.waitUntil { call.phase == .failed }
                XCTAssertTrue(call.failedInChat)
                XCTAssertEqual(parts.captures.count, 1)
            }
        }
        try await classicCall(.reply("Hello")) { call, parts, mailbox in
            parts.captures[0].emitInterrupted()
            try await self.waitUntil { call.phase == .failed }
            XCTAssertFalse(call.failedInChat)
            XCTAssertFalse(mailbox.kinds.contains("guest.classic"))
        }
    }
}

/// A guest call's microphones, recognition, voice and speaker.
@MainActor
private final class ClassicCallParts {
    private(set) var captures: [MockCapture] = []
    var session: GuestSession?
    let recognition: MockDeviceTranscriber
    let voice = ClassicCallVoice()
    let playback = MockPlayback()

    init(words: String, cut: Bool) {
        recognition = MockDeviceTranscriber(transcript: words)
        voice.gaveUp = cut
    }

    func capture() -> MockCapture {
        let mic = MockCapture(permissionGranted: true)
        captures.append(mic)
        return mic
    }

    /// Words, then the quiet that ends them.
    func speak(changingMicrophone: Bool = false) {
        guard let mic = captures.last else { return XCTFail("no microphone open") }
        let now = Date()
        mic.emit(level: 0.2, at: now.addingTimeInterval(1))
        if changingMicrophone { mic.emit(.routeChanged) }
        mic.emit(level: 0.001, at: now.addingTimeInterval(2))
        mic.emit(level: 0.001, at: now.addingTimeInterval(3))
    }
}

@MainActor
private final class ClassicCallVoice: OnDeviceSpeechSynthesizing {
    private(set) var spoken: [String] = []
    var gaveUp = false
    /// It gives up before any audio.
    var silent = false

    func speak(_ text: String, language: String?, onAudio: @escaping @MainActor (Data, Double) -> Void,
               onDone: @escaping @MainActor () -> Void) {
        spoken.append(text)
        Task { @MainActor in
            if !self.silent { onAudio(Data([1, 0]), 22_050) }
            onDone()
        }
    }

    func stop() {}
}
