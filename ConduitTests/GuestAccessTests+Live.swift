import AVFoundation
import XCTest
@testable import Conduit

/// A guest's Live calls (stage 4B) with a stand-in owner and WebRTC peer.
extension GuestAccessTests {
    private static let liveMarker = String(repeating: "a", count: 64)

    @MainActor
    private struct LiveParts {
        let call: GuestLiveCall
        let model: GuestChatModel
        let session: GuestSession
        let mailbox: GuestFakeOwnerMailbox
        let peer: FakeGPTLivePeer

        var kinds: [String] { mailbox.sent.map { $0.opened.kind } }

        func heard(_ text: String) { peer.deliver(["type": "session.input_transcript.delta", "delta": text]) }
        func delegate(_ id: String) { peer.deliver(["type": "session.delegation.created", "delegation": ["id": id, "target": "client"]]) }
    }

    /// `refuse`: the owner's answer to a request kind, by its code.
    @MainActor
    private func liveParts(refuse: [String: String] = [:], microphone: Bool = true, audio: VoiceAudioSessionCoordinator? = nil, microphoneAllowed: Bool = true, shares: [String: String]? = nil, onTurn: ((RoomEnvelope.Opened) -> [(String, GuestJSON)]?)? = nil) throws -> LiveParts {
        var access = try Self.access()
        access.botShares = shares
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            if let code = refuse[opened.kind] {
                return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string(code)]))]
            }
            switch opened.kind {
            case "guest.bots":
                return Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("furina"), "name": .string("Furina"), "live": .bool(true)])]),
                                             "classic": .string(Self.liveMarker)]))
            case "guest.live":
                return Self.ok(opened, .obj(["call": opened.body["call"] ?? .null, "sdp": .string("v=0 answer")]))
            case "guest.live.turn":
                if let onTurn, let given = onTurn(opened) { return given }
                return Self.ok(opened, .obj(["turn": opened.body["turn"] ?? .null, "chat": .string("c_live")]))
            default:
                return Self.ok(opened, .obj([:]))
            }
        }, access: access)
        session.start()
        let peer = FakeGPTLivePeer()
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina", live: true), chat: nil, classic: true)
        let call = GuestLiveCall(makePeer: { peer }, microphone: { microphone }, microphoneAllowed: { microphoneAllowed }, audio: audio ?? VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession()),
                                 times: .init(lateWords: .milliseconds(40), noWords: .milliseconds(200), checkIn: .milliseconds(150),
                                              connect: .milliseconds(700), drop: .milliseconds(80), hangUp: .milliseconds(150)))
        return LiveParts(call: call, model: model, session: session, mailbox: mailbox, peer: peer)
    }

    @MainActor
    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ check: () -> Bool) async {
        for _ in 0..<300 {
            if check() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: \(what)", file: file, line: line)
    }

    @MainActor
    private func connect(_ parts: LiveParts) async {
        parts.call.start(parts.model)
        await waitUntil("the answer is applied") { !parts.peer.acceptedAnswers.isEmpty }
        parts.peer.onConnected?()
        XCTAssertEqual(parts.call.phase, .connecting, "a connection alone hears nothing asked")
        parts.peer.deliver(["type": "session.started", "session": ["id": "s"]])
        XCTAssertEqual(parts.call.phase, .on)
    }

    @MainActor
    func testLiveCallSendsOnlyAnOfferAndRunsWhatIsHandedOverOnce() async throws {
        let parts = try liveParts()
        defer { parts.session.stop() }
        await connect(parts)
        XCTAssertEqual(parts.peer.acceptedAnswers, ["v=0 answer"])
        let start = try XCTUnwrap(parts.mailbox.sent.first { $0.opened.kind == "guest.live" }?.opened.body)
        XCTAssertEqual(start["sdp"]?.string, "v=0 offer")
        XCTAssertEqual(start["classic"]?.string, Self.liveMarker)

        parts.heard("When is")
        parts.delegate("item_1")
        parts.delegate("item_1")
        parts.heard(" dinner?")  // the transcript runs behind the voice
        await waitUntil("the request goes") { parts.model.chat == "c_live" }
        parts.heard("And lunch?")
        parts.delegate("item_2")
        await waitUntil("the next request goes") { parts.kinds.filter { $0 == "guest.live.turn" }.count == 2 }
        let turns = parts.mailbox.sent.filter { $0.opened.kind == "guest.live.turn" }.map(\.opened.body)
        XCTAssertEqual(turns.map { $0["text"]?.string }, ["When is dinner?", "And lunch?"])
        XCTAssertEqual(turns.map { $0["delegation"]?.string }, ["item_1", "item_2"])
        XCTAssertEqual(turns.map { $0["call"]?.string }, [parts.call.id, parts.call.id])
        XCTAssertEqual(turns.map { $0["chat"]?.string }, ["new", "c_live"], "a call keeps to one chat")
        XCTAssertFalse(parts.kinds.contains("guest.send"))
        XCTAssertTrue(parts.peer.sent.isEmpty, "a guest's device sends OpenAI nothing but sound")

        parts.call.end()
        await waitUntil("the owner is told") { parts.kinds.contains("guest.live.end") }
        XCTAssertTrue(parts.peer.closed)
    }

    /// However a call ends, the microphone and the sound stop at once and nothing said runs after.
    @MainActor
    func testLiveCallEndsAtOnceAndRunsNothingAfter() async throws {
        let ways: [(String, @MainActor (LiveParts) -> Void, String, Bool)] = [
            ("the owner ends it", { $0.session.liveOver.send(($0.call.id, "access_changed")) }, "access_changed", false),
            ("the guest hangs up", { $0.call.end() }, "hung_up", true),
            ("the connection fails", { $0.peer.onDisconnected?() }, "lost", true),
        ]
        for (name, stop, reason, tells) in ways {
            let parts = try liveParts()
            defer { parts.session.stop() }
            await connect(parts)
            parts.session.liveOver.send(("another-call", "revoked"))
            XCTAssertEqual(parts.call.phase, .on, "another call's end leaves this one: \(name)")
            parts.heard("Delete it")
            parts.delegate("item_1")
            stop(parts)
            XCTAssertEqual(parts.call.phase, .over(reason), name)
            XCTAssertTrue(parts.peer.closed, name)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(parts.kinds.contains("guest.live.turn"), name)
            XCTAssertEqual(parts.kinds.contains("guest.live.end"), tells, name)
        }
    }

    @MainActor
    func testLiveCallStopsWhenTheOwnerNoLongerHasIt() async throws {
        let parts = try liveParts(refuse: ["guest.live.on": "call_ended"])
        defer { parts.session.stop() }
        await connect(parts)
        await waitUntil("a refused check-in ends the call") { parts.call.phase == .over("lost") }
        XCTAssertTrue(parts.peer.closed)
        XCTAssertFalse(parts.kinds.contains("guest.live.end"))
    }

    @MainActor
    func testLiveCallNeedsAccessTheMicrophoneAndTheOwnersSwitch() async throws {
        let cases: [([String: String], Bool, String)] = [(["guest.bots": "not_yours"], true, "not_yours"), ([:], false, "no_microphone"),
                                                         (["guest.live": "live_off"], true, "live_off")]
        for (refuse, microphone, reason) in cases {
            let parts = try liveParts(refuse: refuse, microphone: microphone)
            defer { parts.session.stop() }
            parts.call.start(parts.model)
            await waitUntil(reason) { parts.call.phase == .over(reason) }
            XCTAssertTrue(parts.peer.acceptedAnswers.isEmpty, reason)
            XCTAssertFalse(parts.kinds.contains("guest.live.end"), reason)
            XCTAssertEqual(parts.kinds.contains("guest.live"), reason == "live_off", reason)
        }
    }

    @MainActor
    func testLiveCallMutesFollowsStandbyAndForgivesAShortDrop() async throws {
        let parts = try liveParts()
        defer { parts.session.stop() }
        await connect(parts)
        parts.call.mute(true)
        XCTAssertFalse(parts.peer.microphoneEnabled)
        parts.peer.deliver(["type": "session.paused"])
        XCTAssertEqual(parts.call.phase, .standby)
        parts.peer.deliver(["type": "session.resumed"])
        XCTAssertEqual(parts.call.phase, .on)
        parts.peer.onConnectionInterrupted?(true)
        parts.peer.onConnectionInterrupted?(false)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(parts.call.phase, .on)
        parts.peer.onConnectionInterrupted?(true)
        await waitUntil("a long drop ends the call") { parts.call.phase == .over("lost") }
    }

    @MainActor
    func testLiveCallGivesUpWithoutOpenAIsEvents() async throws {
        let parts = try liveParts()
        defer { parts.session.stop() }
        parts.call.start(parts.model)
        await waitUntil("the answer is applied") { !parts.peer.acceptedAnswers.isEmpty }
        parts.peer.onConnected?()
        await waitUntil("no events, no call") { parts.call.phase == .over("live_failed") }
        await waitUntil("the owner is told") { parts.kinds.contains("guest.live.end") }
    }

    /// One switch turns WebRTC's sound on and off: a guest's call never starts beside the owner's own.
    @MainActor
    func testLiveCallNeverStartsBesideAnotherCall() async throws {
        let audio = VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession())
        let own = try audio.acquire(.conversationCapture)
        defer { audio.release(own) }
        let parts = try liveParts(audio: audio)
        defer { parts.session.stop() }
        parts.call.start(parts.model)
        await waitUntil("the other call stays") { parts.call.phase == .over("other_call") }
        XCTAssertFalse(parts.kinds.contains("guest.live"))
        XCTAssertNil(parts.peer.microphoneEnabledAtOffer)
    }

    /// The owner's own call, from CarPlay say, ends the guest's before it takes the sound.
    @MainActor
    func testLiveCallGivesWayToAnotherCall() async throws {
        let audio = VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession())
        let parts = try liveParts(audio: audio)
        defer { parts.session.stop() }
        await connect(parts)
        let own = try audio.acquire(.conversationCapture)
        XCTAssertEqual(parts.call.phase, .over("replaced"), "at once, not a turn later")
        XCTAssertTrue(parts.peer.closed)
        audio.release(own)
        XCTAssertFalse(audio.hasGuestCall)
        await waitUntil("the owner is told") { parts.kinds.contains("guest.live.end") }
    }

    /// No screen holds these calls: access ending has to stop the call by itself, in every phase of it.
    @MainActor
    func testLiveCallEndsByItselfWhenItsAccessDoes() async throws {
        for phase in ["connecting", "on"] {
            let revoked = try liveParts()
            if phase == "on" {
                await connect(revoked)
                revoked.heard("Delete it")
                revoked.delegate("item_1")
            } else {
                revoked.call.start(revoked.model)
            }
            try revoked.mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
            await waitUntil("revoked while \(phase)") { revoked.call.phase == .over("revoked") }
            XCTAssertTrue(revoked.peer.closed || revoked.peer.microphoneEnabledAtOffer == nil, phase)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(revoked.kinds.contains("guest.live.turn"), phase)
        }

        let left = try liveParts()
        await connect(left)
        left.session.stop()
        XCTAssertEqual(left.call.phase, .over("revoked"), "at once")

        // Another bot's sharing leaves it alone; its own, taken back or shared anew, doesn't.
        for (shares, reason) in [(["furina": "s1", "nahida": "s2"], nil), (["furina": "s9"], "access_changed"), (["nahida": "s2"], "access_changed")] as [([String: String], String?)] {
            let parts = try liveParts(shares: ["furina": "s1"])
            defer { parts.session.stop() }
            await connect(parts)
            parts.session.update { access in
                access.botShares = shares
                access.bots = shares.keys.sorted().map { GuestBot(id: $0, name: $0) }
            }
            let expected: GuestLiveCall.Phase = reason.map { GuestLiveCall.Phase.over($0) } ?? .on
            XCTAssertEqual(parts.call.phase, expected, "\(shares)")
            XCTAssertEqual(parts.peer.closed, reason != nil, "\(shares)")
            parts.call.end()
            guard reason != nil else { continue }
            let asked = parts.kinds.filter { $0 == "guest.live" }.count
            parts.call.start(parts.model)
            XCTAssertEqual(parts.call.phase, .over("access_changed"), "the old chat starts no call on a new sharing")
            XCTAssertEqual(parts.kinds.filter { $0 == "guest.live" }.count, asked)
        }
    }

    /// One guest call at a time, whichever screen started it: the second leaves the first and what makes it give way alone.
    @MainActor
    func testASecondGuestCallIsRefusedAndTheFirstStillGivesWay() async throws {
        let audio = VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession())
        let first = try liveParts(audio: audio), second = try liveParts(audio: audio)
        defer { first.session.stop(); second.session.stop() }
        first.call.start(first.model)
        second.call.start(second.model)
        XCTAssertEqual(second.call.phase, .over("other_call"), "also while the first only connects")
        second.call.end()
        await waitUntil("the first goes on") { !first.peer.acceptedAnswers.isEmpty }
        XCTAssertFalse(second.kinds.contains("guest.live"))
        let own = try audio.acquire(.conversationCapture)
        XCTAssertEqual(first.call.phase, .over("replaced"))
        audio.release(own)
        second.call.start(second.model)
        await waitUntil("and then the second can") { !second.peer.acceptedAnswers.isEmpty }
        // The first, over already, doesn't let go of the second's.
        first.call.end()
        XCTAssertTrue(audio.hasGuestCall)
        second.call.end()
        XCTAssertFalse(audio.hasGuestCall)
    }

    /// The owner's own call can hold no microphone for a while (Classic, thinking): no guest call starts then.
    @MainActor
    func testGuestCallsNeverStartDuringTheOwnersCallOrWithNobodyToAllowTheMicrophone() async throws {
        let audio = VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession())
        let parts = try liveParts(audio: audio, microphoneAllowed: false)
        defer { parts.session.stop() }
        audio.isOwnCallOn = { true }
        parts.call.start(parts.model)
        XCTAssertEqual(parts.call.phase, .over("other_call"))
        audio.isOwnCallOn = { false }
        parts.call.start(parts.model, asksPermission: false)
        XCTAssertEqual(parts.call.phase, .over("no_microphone"))
        XCTAssertFalse(audio.hasGuestCall)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(parts.kinds.isEmpty, "nothing was asked of the owner's Hermes")
    }

    /// The peer taking the microphone for its own offer isn't another call; one starting before the offer is ready is.
    @MainActor
    func testLiveCallGivesWayWhileItsOfferIsMade() async throws {
        let audio = VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession())
        let parts = try liveParts(audio: audio)
        defer { parts.session.stop() }
        var afterItsOwn: GuestLiveCall.Phase?
        var leases: [VoiceAudioLease] = []
        parts.peer.beforeOfferReturns = {
            if let own = try? audio.acquire(.conversationCapture) { leases.append(own) }
            afterItsOwn = parts.call.phase
            if let other = try? audio.acquire(.conversationCapture) { leases.append(other) }
        }
        parts.call.start(parts.model)
        await waitUntil("the other call ends it") { parts.call.phase == .over("replaced") }
        XCTAssertEqual(afterItsOwn, .connecting)
        XCTAssertEqual(leases.count, 2)
        XCTAssertFalse(parts.kinds.contains("guest.live"), "no call was asked for")
        leases.forEach { audio.release($0) }
    }

    /// The owner's push-to-talk call takes no microphone as it starts, so it can begin unnoticed during the offer.
    @MainActor
    func testLiveCallNeverComesOnBesideAnOwnersCallThatBeganDuringItsOffer() async throws {
        let audio = VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession())
        let parts = try liveParts(audio: audio)
        defer { parts.session.stop() }
        audio.isOwnCallOn = { false }
        parts.peer.beforeOfferReturns = {
            audio.isOwnCallOn = { true }
            audio.guestCallMustYield()
        }
        parts.call.start(parts.model)
        await waitUntil("the owner's call goes first") { parts.call.phase == .over("replaced") }
        XCTAssertTrue(parts.peer.closed)
        XCTAssertFalse(audio.hasGuestCall)
        XCTAssertFalse(parts.kinds.contains("guest.live"), "no call was asked for")
    }

    /// Started with no screen, nothing but the call holds its chat: what's asked still goes, and the end lets go of it.
    @MainActor
    func testLiveCallKeepsItsChatWhenItsCallerDoesNot() async throws {
        let parts = try liveParts()
        defer { parts.session.stop() }
        weak var chat: GuestChatModel?
        do {
            let model = GuestChatModel(session: parts.session, bot: parts.model.bot, chat: nil, classic: true)
            chat = model
            parts.call.start(model)
        }
        await waitUntil("the answer is applied") { !parts.peer.acceptedAnswers.isEmpty }
        parts.peer.onConnected?()
        parts.peer.deliver(["type": "session.started", "session": ["id": "s"]])
        XCTAssertEqual(parts.call.phase, .on)
        parts.heard("What's for dinner?")
        parts.delegate("item_1")
        await waitUntil("the request goes") { parts.kinds.contains("guest.live.turn") }
        parts.call.end()
        await waitUntil("the chat is let go") { chat == nil }
    }

    /// The first request's answer comes late, after a second one was refused: it still names the chat.
    @MainActor
    func testLiveCallsLateAnswerNamesTheChatAfterARefusedRequest() async throws {
        let parts = try liveParts(onTurn: { opened in
            if opened.body["delegation"]?.string == "item_1" { return [] }
            return [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("busy")]))]
        })
        defer { parts.session.stop() }
        func ask(_ item: String) async -> Bool {
            await parts.model.liveRequest("Words", marker: Self.liveMarker, live: GuestLiveTurn(call: "c1", delegation: item))
        }
        let unanswered = await ask("item_1")
        XCTAssertTrue(unanswered, "it may have gone: it stays in the chat")
        let refused = await ask("item_2")
        XCTAssertFalse(refused)
        let sent = try XCTUnwrap(parts.mailbox.sent.first { $0.opened.body["delegation"]?.string == "item_1" }?.opened)
        let turn = try XCTUnwrap(sent.body["turn"]?.string)
        let answer = GuestJSON.obj(["req": sent.body["req"] ?? .null, "ok": .bool(true),
                                    "data": .obj(["turn": sent.body["turn"] ?? .null, "chat": .string("c_live")])])
        try parts.mailbox.deliver(kind: "guest.reply", body: answer, link: "dev_owner")
        await waitUntil("the late answer is taken") { parts.session.chatOfTurn[turn] == "c_live" }
        await parts.model.tick()
        XCTAssertEqual(parts.model.chat, "c_live")
    }

    /// The voice can't end the call: a whole hang-up ends it here and is never a request, handed over or not.
    @MainActor
    func testLiveCallEndsOnAWholeHangUpAndNeverHandsItOver() async throws {
        let cases: [([String], Bool)] = [(["Hang up."], true), (["Okay, hang up please."], true), (["Goodbye!"], true), (["Hang", " up"], true),
                                         (["End", " the", " call"], true),
                                         (["Don't hang up, check the weather."], false), (["Hang up the laundry reminder."], false)]
        for (said, ends) in cases {
            for handedOver in [true, false] {
                let parts = try liveParts()
                await connect(parts)
                for piece in said { parts.heard(piece) }
                if handedOver { parts.delegate("item_1") }
                if ends {
                    await waitUntil("\(said) hangs up") { parts.call.phase == .over("hung_up") }
                    await waitUntil("the owner is told") { parts.kinds.contains("guest.live.end") }
                } else if handedOver {
                    await waitUntil("\(said) is a request") { parts.kinds.contains("guest.live.turn") }
                } else {
                    try await Task.sleep(for: .milliseconds(300))
                }
                XCTAssertEqual(parts.call.phase == .on, !ends, "\(said)")
                XCTAssertEqual(parts.kinds.contains("guest.live.turn"), handedOver && !ends, "\(said)")
                parts.call.end()
                parts.session.stop()
            }
        }
    }

    func testLiveCallWaitsForTheRestOfWhatSoundsLikeAHangUp() {
        var words = GuestHeardWords()
        words.heard("Hang up", now: 0)
        XCTAssertTrue(words.hangUp)
        words.heard(" the laundry", now: 1.5)
        XCTAssertFalse(words.hangUp)
        XCTAssertEqual(words.take(), "Hang up the laundry")
        words.heard("Hang", now: 10)
        XCTAssertTrue(words.startsHangUp)
        XCTAssertFalse(words.isRequest, "its last word may still come")
        _ = words.take()  // handed over before its last word
        words.heard(" up", now: 10.5)
        XCTAssertTrue(words.hangUp)
        words.heard("What's the weather?", now: 15)
        _ = words.take()
        words.heard("hang up", now: 16)  // right after a request was handed over
        XCTAssertTrue(words.hangUp)
        _ = words.take()
        words.heard("Book a table.", now: 17.5)
        words.heard("And a tax", now: 18)  // at once, with the voice silent: two things
        words.heard("i.", now: 18.2)
        XCTAssertEqual(words.take(), "Book a table.\nAnd a taxi.")
        words.heard("Hang", now: 18.5)
        words.heard(" up", now: 21)  // far apart in silence: not one hang-up
        XCTAssertFalse(words.hangUp)
        words.heard("Don't", now: 24)
        words.spoke("Shall I read it all out?")
        words.heard(" hang up", now: 28)  // talked over, however long
        XCTAssertFalse(words.hangUp)
    }

    /// What a call asks names its own chat: what waits in the bot's new chat stays there.
    @MainActor
    func testLiveCallLeavesTheNewChatsDraftAlone() async throws {
        let parts = try liveParts()
        defer { parts.session.stop() }
        let new = { GuestChatModel(session: parts.session, bot: parts.model.bot, chat: nil) }
        let before = new()
        before.keepUnsent("First message")
        before.boxWords = "Next one"
        await connect(parts)
        parts.heard("When is dinner?")
        parts.delegate("item_1")
        await waitUntil("the call has its chat") { parts.model.chat == "c_live" }
        XCTAssertTrue(parts.model.unsent.isEmpty)
        XCTAssertEqual(parts.model.boxWords, "")
        let after = new()
        XCTAssertEqual(after.unsent, ["First message"])
        XCTAssertEqual(after.boxWords, "Next one")
        parts.call.end()
    }

    @MainActor
    func testLiveCallThatOpenAIRefusesToStartEnds() async throws {
        let parts = try liveParts()
        defer { parts.session.stop() }
        parts.call.start(parts.model)
        await waitUntil("the answer is applied") { !parts.peer.acceptedAnswers.isEmpty }
        parts.peer.onConnected?()
        parts.peer.deliver(["type": "error", "error": ["code": "bad", "message": "no"]])
        XCTAssertEqual(parts.call.phase, .over("live_failed"))
    }

    @MainActor
    func testLiveCallShowsWhenItsSoundIsPaused() async throws {
        let parts = try liveParts()
        defer { parts.session.stop() }
        await connect(parts)
        parts.peer.onAudioPaused?(true)
        XCTAssertTrue(parts.call.soundPaused)
        parts.peer.onAudioPaused?(false)
        XCTAssertFalse(parts.call.soundPaused)
        XCTAssertFalse(parts.call.sent)
        parts.call.end()
        XCTAssertNotEqual(GuestLiveCall.overText("hung_up", sent: false), GuestLiveCall.overText("hung_up", sent: true))
    }

    func testLiveCallHandsOverTheLastThingAsked() {
        var words = GuestHeardWords()
        XCTAssertTrue(words.isEmpty)
        words.heard("Tell me", now: 0)
        words.heard(" a joke", now: 0.5)
        words.spoke("Two muffins sat in an oven.")
        words.heard("When is", now: 9)
        words.spoke("It")
        words.heard(" dinner?", now: 10)  // the voice cut in: still one question
        XCTAssertEqual(words.take(), "When is dinner?")
        XCTAssertTrue(words.isEmpty)
        words.heard("Dinner is late", now: 20)
        words.spoke("Shall I ask them?")
        words.heard("Yes", now: 25)
        XCTAssertEqual(words.take(), "Dinner is late\nYes", "what the voice asked back about goes along")
        words.heard("Book a table", now: 30)
        words.heard(" ", now: 31)
        words.heard("And a taxi", now: 32.5)  // a pause with no word from the voice: two things, not one run together
        words.spoke("For how many?")
        words.heard("Two", now: 33)  // answered at once
        XCTAssertEqual(words.take(), "Book a table\nAnd a taxi\nTwo")
        words.heard(String(repeating: "x", count: 33_000), now: 40)
        XCTAssertEqual(words.take().count, 32_000)
        words.heard(String(repeating: "e\u{301}", count: 20_000), now: 50)
        XCTAssertEqual(words.take().unicodeScalars.count, 32_000, "counted as the owner's Hermes counts")
        words.heard("When is", now: 60)
        words.spoke("For how many?")
        words.heard(" dinner?", now: 61)  // a question cut in: still one question
        XCTAssertEqual(words.take(), "When is dinner?")
        words.heard("Hi", now: 70)
        words.spoke("Hello.")
        words.heard("Check the weather", now: 71.5)
        XCTAssertEqual(words.take(), "Check the weather", "small talk the voice answered stays out")
    }

    /// A Live turn asked after a relaunch goes again as that call's, never as a typed message.
    @MainActor
    func testLiveTurnResendsAsItsCalls() async throws {
        let open = GuestOpenTurn(turn: "t_open", chat: "c_1", bot: "furina", text: "Hi", lastContiguous: -1, sentAt: Date(timeIntervalSince1970: 1),
                                 retryOf: nil, classic: Self.liveMarker, live: GuestLiveTurn(call: "call-0001", delegation: "item_1"))
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false),
                                   "code": .string(opened.kind == "guest.sync" ? "unknown" : "call_ended")]))]
        }, openTurns: [open])
        session.start()
        defer { session.stop() }
        await waitUntil("the turn goes again") { mailbox.sent.contains { $0.opened.kind == "guest.live.turn" } }
        let body = try XCTUnwrap(mailbox.sent.first { $0.opened.kind == "guest.live.turn" }?.opened.body)
        XCTAssertEqual(body["call"]?.string, "call-0001")
        XCTAssertEqual(body["delegation"]?.string, "item_1")
        XCTAssertFalse(mailbox.sent.contains { ["guest.send", "guest.classic"].contains($0.opened.kind) })
        // Its call is over, so it never runs: said as that, with nothing to retry.
        let model = GuestChatModel(session: session, bot: GuestBot(id: "furina", name: "Furina", live: true), chat: "c_1")
        await waitUntil("the refusal shows") {
            model.reply("t_open") == .refused(GuestChatModel.refusal("call_ended", bot: "Furina") ?? "")
        }
    }

    /// A call's requests go to one chat: a late answer to any of them names it.
    @MainActor
    func testLiveCallsFirstRequestStillNamesItsChatAfterALaterOne() async throws {
        var asked: [RoomEnvelope.Opened] = []
        let parts = try liveParts(onTurn: { opened in
            asked.append(opened)
            return []  // no answer comes in time
        })
        defer { parts.session.stop() }
        let turns = { asked.compactMap { $0.body["turn"]?.string } }
        await connect(parts)
        parts.heard("When is dinner?")
        parts.delegate("item_1")
        await waitUntil("the first is asked twice, then waited for no longer") { asked.count == 2 && !parts.model.sending }
        parts.heard("And lunch?")
        parts.delegate("item_2")
        await waitUntil("so is the second") { asked.count == 4 && !parts.model.sending }
        XCTAssertNil(parts.model.chat)
        XCTAssertEqual(Set(turns()).count, 2)
        let first = asked[0]
        try parts.mailbox.deliver(kind: "guest.reply", body: .obj([
            "req": first.body["req"] ?? .null, "ok": .bool(true),
            "data": .obj(["turn": first.body["turn"] ?? .null, "chat": .string("c_live")]),
        ]), link: first.link)
        await waitUntil("the late answer lands") { parts.session.chatOfTurn[turns()[0]] == "c_live" }
        await parts.model.tick()
        XCTAssertEqual(parts.model.chat, "c_live")
    }

    // MARK: - The owner's switch

    @MainActor
    func testOwnerReadsAndSetsLiveCallsPerBot() async throws {
        let stub = GuestsRouteStub()
        stub.answer = { path, method, _ in
            method == "POST" ? ["ok": true, "bot": "furina", "enabled": true, "available": true, "reason": NSNull()]
                : ["bots": ["furina": ["enabled": false, "available": false, "reason": "no_key"]]]
        }
        let live = GuestLiveSettings()
        await live.load(["furina"], client: stub.client)
        XCTAssertEqual(live.settings["furina"]?.reason, "no_key")
        XCTAssertNotNil(live.settings["furina"].flatMap(GuestLiveSettings.problem))
        await live.set("furina", true, client: stub.client)
        XCTAssertEqual(live.settings["furina"]?.enabled, true)
        XCTAssertNil(live.settings["furina"].flatMap(GuestLiveSettings.problem))
        XCTAssertEqual(stub.calls.last?.body, ["bot": "furina", "enabled": true] as NSDictionary)

        // The change went through, its answer didn't: the switch shows what the host has.
        stub.answer = { _, method, _ in
            if method == "POST" { throw URLError(.timedOut) }
            return ["bots": ["furina": ["enabled": false, "available": true, "reason": NSNull()]]]
        }
        await live.set("furina", false, client: stub.client)
        XCTAssertEqual(live.settings["furina"]?.enabled, false)
        XCTAssertNotNil(live.error)

        // Neither the change nor the look after it got through: nobody knows, and it says so.
        stub.answer = { _, _, _ in throw URLError(.notConnectedToInternet) }
        await live.set("furina", true, client: stub.client)
        XCTAssertEqual(live.error?.contains("We don't know"), true, live.error ?? "")
        let shown = live.settings
        XCTAssertFalse(shown.isEmpty)
        await live.load(["furina"], client: stub.client)
        XCTAssertEqual(live.settings, shown, "a host that isn't reached doesn't take the switch away")
        for status in [0, 503] {
            stub.answer = { _, _, _ in throw DashboardTicketBridgeError.http(status: status, detail: "Load failed") }
            await live.load(["furina"], client: stub.client)
            XCTAssertEqual(live.settings, shown, "nor one the dashboard's bridge couldn't reach (\(status))")
        }

        stub.answer = { _, _, _ in throw GuestsRouteStub.refusal("not_found", status: 404) }
        await live.load(["furina"], client: stub.client)
        XCTAssertTrue(live.settings.isEmpty, "an older plugin shows no switch")
    }

    /// Two looks at once (the invite sheet closing): the later one's answer stays.
    @MainActor
    func testOwnersLiveSwitchKeepsTheNewestRead() async throws {
        var waiting: [CheckedContinuation<[String: Any], Never>] = []
        let client = GuestsClient { _, _, _, _ in await withCheckedContinuation { waiting.append($0) } }
        let live = GuestLiveSettings()
        let answer = { (on: Bool) -> [String: Any] in ["bots": ["furina": ["enabled": on, "available": true, "reason": NSNull()]]] }
        let older = Task { await live.load(["furina"], client: client) }
        await waitUntil("the first look") { waiting.count == 1 }
        let newer = Task { await live.load(["furina"], client: client) }
        await waitUntil("the second look") { waiting.count == 2 }
        waiting[1].resume(returning: answer(true))
        await newer.value
        waiting[0].resume(returning: answer(false))
        await older.value
        XCTAssertEqual(live.settings["furina"]?.enabled, true)
    }

    @MainActor
    func testOwnerSeesWhatAGuestsLiveCallsCost() throws {
        var row = Self.guestRow
        let plain = try XCTUnwrap(GuestsClient.guest(row))
        XCTAssertNil(OwnerGuestsModel.callUsageLine(plain))
        row["usage"] = ["month": ["turns": 3, "call_seconds": 600, "call_cost_usd": 0.5]]
        let line = try XCTUnwrap(OwnerGuestsModel.callUsageLine(try XCTUnwrap(GuestsClient.guest(row))))
        XCTAssertTrue(line.contains("10"), line)
        XCTAssertTrue(line.contains("50"), line)
        // A host that counts the time but not the cost: no "$0.00".
        row["usage"] = ["month": ["turns": 3, "call_seconds": 600]]
        let uncosted = try XCTUnwrap(OwnerGuestsModel.callUsageLine(try XCTUnwrap(GuestsClient.guest(row))))
        XCTAssertTrue(uncosted.contains("10"), uncosted)
        XCTAssertFalse(uncosted.contains("$"), uncosted)
    }
}

/// A coordinator's session for tests: nothing on this device changes.
@MainActor
final class SilentVoiceAudioSession: VoiceAudioSessionControlling {
    var isOtherAudioPlaying = false
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {}
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {}
}
