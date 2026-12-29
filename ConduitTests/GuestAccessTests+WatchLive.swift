//
//  GuestAccessTests+WatchLive.swift
//  ConduitTests
//
//  A guest's Live call on their Apple Watch (WatchGuestLiveCall) with a
//  stand-in owner, link and sound. No real call, key or audio.
//

import Foundation
import XCTest
@testable import Conduit

@MainActor
private final class FakeWatchLine: WatchGuestLiveLine {
    let audio: WatchGuestLiveAudio
    var onMessage: ((Data) -> Void)?
    var onEvent: ((String, [String: Any]) -> Void)?
    private(set) var closed = false
    private(set) var streamID = Data()
    /// What the Watch sent, opened with the grant's key.
    private(set) var got: [(kind: WatchAudioBridgeWire.Kind, plain: Data)] = []
    private var sent: UInt64 = 0

    init(_ audio: WatchGuestLiveAudio) { self.audio = audio }

    private var keys: WatchAudioBridgeWire.Keys { WatchAudioBridgeWire.Keys(root: audio.root, streamID: streamID)! }

    func send(_ data: Data, done: ((Bool) -> Void)?) {
        if data.first == WatchAudioBridgeWire.helloType {
            streamID = Data(data.dropFirst().prefix(16))
        } else if let opened = try? WatchAudioBridgeWire.open(data, keys: keys, direction: .watchToHost, grantID: audio.grantID, streamID: streamID) {
            got.append((opened.kind, opened.plain))
        } else {
            XCTFail("a message the owner's Hermes can't open")
        }
        done?(true)
    }

    func ping(done: @escaping (Bool) -> Void) { done(true) }
    func close() { closed = true }

    func give(_ plain: Data, _ kind: WatchAudioBridgeWire.Kind) throws {
        let message = try WatchAudioBridgeWire.seal(plain, kind: kind, counter: sent, keys: keys, direction: .hostToWatch,
                                                    grantID: audio.grantID, streamID: streamID)
        sent += 1
        onMessage?(message)
    }

    func start() throws {
        onEvent?("open", [:])
        try give(Data(#"{"type":"started","engine":"gpt_live","input_rate":16000,"output_rate":24000,"events":"ga"}"#.utf8), .control)
    }

    func event(_ object: [String: Any]) throws { try give(JSONSerialization.data(withJSONObject: object), .event) }
}

@MainActor
private final class FakeWatchSound: WatchGuestLiveSound {
    var onCapture: (([Int16]) -> Void)?
    var onPaused: ((Bool) -> Void)?
    var refusal: String?
    private(set) var started = false
    private(set) var stopped = false
    private(set) var played: [Int16] = []
    func start() async -> String? {
        started = true
        return refusal
    }
    func play(_ samples: [Int16]) { played += samples }
    func hush() {}
    /// The Watch's own buffering, on a clock the test moves.
    private var microphone = WatchGuestMicrophone(batch: 1_600)
    var now: TimeInterval = 100
    func forget() { microphone.forget(at: now) }
    private(set) var tapSince: TimeInterval = 0
    private(set) var taps = 1
    /// A buffer the microphone recorded until `end`, handed over now.
    func hear(_ samples: [Int16], endingAt end: TimeInterval) {
        hear(samples, start: end - Double(samples.count) / 16_000)
    }
    /// One that says it began at `start`, or doesn't say, through the tap there is now.
    func hear(_ samples: [Int16], start: TimeInterval?) {
        switch microphone.heard(samples, .init(start: start, handedOver: now, tapSince: tapSince), tapWouldBeSince: now - 0.01) {
        case .sends(let ready): onCapture?(ready)
        case .dropped(freshTap: true): (tapSince, taps) = (now - 0.01, taps + 1)
        case .waits, .dropped: break
        }
    }
    func resume() {}
    func tick() {}
    func stop() { stopped = true }
}

/// How the stand-in owner answers. Its mailbox asks off the main thread.
private final class WatchLiveOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var grantNow = "grant-1"
    private var asksFirst = false
    /// The relay grant the owner's Hermes names now.
    var grant: String {
        get { lock.withLock { grantNow } }
        set { lock.withLock { grantNow = newValue } }
    }
    /// A request waits for the guest's OK.
    var needsOK: Bool {
        get { lock.withLock { asksFirst } }
        set { lock.withLock { asksFirst = newValue } }
    }
}

extension GuestAccessTests {
    @MainActor
    private final class WatchLiveParts {
        var call: WatchGuestLiveCall!
        var model: GuestChatModel!
        var session: GuestSession!
        var mailbox: GuestFakeOwnerMailbox!
        let sound = FakeWatchSound()
        var lines: [FakeWatchLine] = []
        var now: TimeInterval = 0
        var holds: [Bool] = []
        let owner = WatchLiveOwner()
        var mayStart = true
        var attention = 0
        var needsOK: Bool?
        /// Weak: a call says it's over in a task of its own, which can outlive the test.
        func start() {
            call.start(model, holding: { [weak self] in self?.holds.append($0) }, mayStart: { mayStart },
                       attention: { [weak self] needsOK in
                self?.attention += 1
                self?.needsOK = needsOK
            })
        }

        var line: FakeWatchLine { lines.last! }
        func count(_ kind: String) -> Int { mailbox.bodies(kind).count }
    }

    private static func watchAudio(_ grant: String, url: String = "wss://push.example/v1/watch-audio/g/watch") -> GuestJSON {
        .obj(["url": .string(url), "grant": .string(grant), "key": .string(Data(repeating: 7, count: 32).base64URLEncoded()),
              "watch_key": .string("watch-key"), "version": .int(1)])
    }

    @MainActor
    private func watchLiveParts(features: [String] = ["watch", "watch-live"], live: Bool = true, checkIn: Duration = .milliseconds(150)) throws -> WatchLiveParts {
        let parts = WatchLiveParts()
        var access = try Self.access()
        access.featureList = features
        access.bots = [GuestBot(id: "furina", name: "Furina", live: live ? true : nil)]
        let marker = String(repeating: "a", count: 64)
        let owner = parts.owner
        let (session, mailbox, _, _) = try sessionFixture(respond: { opened in
            switch opened.kind {
            case "guest.bots":
                return Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("furina"), "name": .string("Furina"), "live": .bool(live)])]),
                                             "features": .array(features.map(GuestJSON.string)), "classic": .string(marker)]))
            case "guest.live", "guest.live.on":
                return Self.ok(opened, .obj(["call": opened.body["call"] ?? .null, "audio": Self.watchAudio(owner.grant)]))
            case "guest.live.turn":
                let turn = opened.body["turn"] ?? .null
                let prompt: [(String, GuestJSON)] = owner.needsOK ? [("guest.prompt", .obj([
                    "turn": turn, "n": .int(0), "prompt": .string("p1"), "kind": .string("approval"),
                    "text": .string("Send the email?"), "choices": .array([.string("once"), .string("deny")]),
                ]))] : []
                return Self.ok(opened, .obj(["turn": turn, "chat": .string("c_live")])) + prompt
            default:
                return Self.ok(opened, .obj([:]))
            }
        }, access: access)
        session.start()
        parts.session = session
        parts.mailbox = mailbox
        parts.model = GuestChatModel(session: session, bot: access.bots[0], chat: nil, classic: true, uploadsRoot: Self.tempRoot())
        let sound = parts.sound
        parts.call = WatchGuestLiveCall(line: { [weak parts] audio in
            let line = FakeWatchLine(audio)
            parts?.lines.append(line)
            return line
        }, sound: { sound }, times: .init(
            lateWords: .milliseconds(30), noWords: .milliseconds(200), hangUp: .milliseconds(100), checkIn: checkIn,
            started: .seconds(2), retry: .milliseconds(20), away: 40, tick: .milliseconds(20), pingEvery: 20), clock: { [weak parts] in parts?.now ?? 0 })
        return parts
    }

    @MainActor
    private func onWatchCall(_ parts: WatchLiveParts) async throws {
        parts.start()
        try await waitUntil { !parts.lines.isEmpty }
        try parts.line.start()
        XCTAssertEqual(parts.call.phase, .on)
    }

    /// The owner's Hermes is asked to carry the sound, after the microphone is there; only sound goes up, sealed.
    @MainActor
    func testWatchLiveCallSendsOnlySound() async throws {
        let parts = try watchLiveParts()
        defer { parts.call.end(); parts.session.stop() }
        try await onWatchCall(parts)
        let asked = try XCTUnwrap(parts.mailbox.bodies("guest.live").first)
        XCTAssertEqual(asked["audio"]?.string, "host")
        XCTAssertNil(asked["sdp"])
        XCTAssertTrue(parts.sound.started)
        parts.sound.onCapture?([1, 2, 3])
        parts.call.mute(true)
        parts.sound.onCapture?([4])
        try parts.line.give(WatchAudioBridgeWire.pcm([9, 8]), .audio)
        XCTAssertEqual(parts.line.got.map(\.kind), [.control, .audio])
        XCTAssertEqual(parts.line.got.last.map { WatchAudioBridgeWire.samples($0.plain) }, [1, 2, 3])
        XCTAssertEqual(parts.sound.played, [9, 8])
        let start = try GuestJSON.parse(parts.line.got[0].plain)
        XCTAssertEqual(Set(start.members?.map(\.key) ?? []), ["type", "engine"])
        XCTAssertEqual(parts.holds, [true])
    }

    /// The samples that went up on `line`, in order.
    @MainActor
    private static func sentUp(_ line: FakeWatchLine) -> [Int16] {
        line.got.filter { $0.kind == .audio }.flatMap { WatchAudioBridgeWire.samples($0.plain) }
    }

    /// 50 ms of a sound no other has.
    private static func sound(_ mark: Int16) -> [Int16] { Array(repeating: mark, count: 800) }

    /// Said while muted: not in what's sent, whether it waited in a part batch, was still on its way from the
    /// microphone at the unmute, or ran across it. What's said after goes out whole, once.
    @MainActor
    func testNothingSaidWhileMutedGoesOut() async throws {
        let parts = try watchLiveParts()
        defer { parts.call.end(); parts.session.stop() }
        try await onWatchCall(parts)
        let sound = parts.sound
        // Said before, in full: it goes out. The part batch after it goes with the mute.
        sound.now = 101
        sound.hear(Self.sound(1), endingAt: 100.95)
        sound.hear(Self.sound(2), endingAt: 101)
        sound.hear(Self.sound(90), endingAt: 101.05)
        sound.now = 101.05
        parts.call.mute(true)
        XCTAssertEqual(Self.sentUp(parts.line), Self.sound(1) + Self.sound(2))
        // Muted: recorded before the mute and handed over now, then more than a full batch.
        for (mark, end) in [(91, 101.04), (92, 102), (93, 102.05), (94, 102.10)] as [(Int16, TimeInterval)] {
            sound.now = end + 0.02
            sound.hear(Self.sound(mark), endingAt: end)
        }
        // A part batch still waits at the unmute, however the batches fell.
        sound.now = 102.13
        sound.hear(Array(repeating: 97, count: 400), endingAt: 102.125)
        parts.call.mute(false)
        // Recorded while muted, handed over after the unmute; then one that began muted and ended after.
        sound.now = 102.18
        sound.hear(Self.sound(95), endingAt: 102.12)
        sound.hear(Self.sound(96), endingAt: 102.17)
        XCTAssertEqual(Self.sentUp(parts.line), Self.sound(1) + Self.sound(2))
        for (mark, end) in [(3, 102.22), (4, 102.27), (5, 102.32), (6, 102.37)] as [(Int16, TimeInterval)] {
            sound.now = end + 0.01
            sound.hear(Self.sound(mark), endingAt: end)
        }
        XCTAssertEqual(Self.sentUp(parts.line), (1...6).flatMap { Self.sound($0) })
    }

    /// Sound recorded while muted that comes after the unmute, however late and whatever its time says, or says
    /// nothing: never sent. New sound still is, whole and once, also when the microphone gives no times at all.
    @MainActor
    func testSoundOfUnknownAgeNeverCrossesAnUnmute() async throws {
        // How the old buffer comes (start, handed over), and whether the new ones say when they began.
        let cases: [(name: String, start: TimeInterval?, at: TimeInterval, timed: Bool)] = [
            ("late", 101.94, 102.2, true), ("no time", nil, 102.2, false), ("a time to come", 200, 102.2, false),
            ("very late", 101.94, 112.2, true), ("a clock that stands still", 5, 102.8, false),
        ]
        for one in cases {
            let parts = try watchLiveParts(checkIn: .seconds(60))
            try await onWatchCall(parts)
            let sound = parts.sound
            sound.now = 101
            parts.call.mute(true)
            sound.now = 102
            parts.call.mute(false)
            sound.now = one.at
            sound.hear(Self.sound(90), start: one.start)
            for index in 1...4 {
                sound.now = one.at + 0.05 * Double(index) + 0.02
                sound.hear(Self.sound(Int16(index)), start: one.timed ? sound.now - 0.05 : one.start)
            }
            XCTAssertEqual(Self.sentUp(parts.line), (1...4).flatMap { Self.sound(Int16($0)) }, one.name)
            XCTAssertLessThanOrEqual(sound.taps, 2, one.name)
            parts.call.end()
            parts.session.stop()
        }
    }

    /// The same over a new link: sound without a time that was said while away isn't sent on it.
    @MainActor
    func testSoundOfUnknownAgeNeverCrossesAReconnect() async throws {
        let parts = try watchLiveParts(checkIn: .seconds(60))
        defer { parts.call.end(); parts.session.stop() }
        try await onWatchCall(parts)
        let sound = parts.sound
        parts.line.onEvent?("close", ["code": 1006])
        try await waitUntil { parts.lines.count == 2 }
        sound.now = 102
        try parts.line.start()
        // The first comes before a fresh tap could help, the next asks for one.
        for (mark, now) in [(90, 102.01), (91, 102.06), (1, 102.12), (2, 102.17)] as [(Int16, TimeInterval)] {
            sound.now = now
            sound.hear(Self.sound(mark), start: nil)
        }
        XCTAssertEqual(Self.sentUp(parts.line), Self.sound(1) + Self.sound(2))
        XCTAssertEqual(sound.taps, 2, "one fresh tap for one boundary")
    }

    /// Said while the link was down, or on its way when the new one started: not sent on it. After that, whole and once.
    @MainActor
    func testNothingSaidWhileAwayGoesOutOnTheNewLink() async throws {
        let parts = try watchLiveParts(checkIn: .seconds(60))
        defer { parts.call.end(); parts.session.stop() }
        try await onWatchCall(parts)
        let sound = parts.sound, first = parts.line
        sound.now = 101
        sound.hear(Self.sound(90), endingAt: 101)
        first.onEvent?("close", ["code": 1006])
        sound.now = 101.06
        sound.hear(Self.sound(91), endingAt: 101.05)
        sound.hear(Self.sound(92), endingAt: 101.10)
        try await waitUntil { parts.lines.count == 2 }
        sound.now = 102
        try parts.line.start()
        sound.now = 102.05
        sound.hear(Self.sound(93), endingAt: 101.99)
        sound.hear(Self.sound(94), endingAt: 102.03)
        for (mark, end) in [(1, 102.09), (2, 102.14)] as [(Int16, TimeInterval)] {
            sound.now = end + 0.01
            sound.hear(Self.sound(mark), endingAt: end)
        }
        XCTAssertEqual(Self.sentUp(first), [])
        XCTAssertEqual(Self.sentUp(parts.line), Self.sound(1) + Self.sound(2))
    }

    /// No microphone: nothing that costs the owner money is asked for.
    @MainActor
    func testWatchLiveCallWithoutAMicrophoneAsksForNoCall() async throws {
        let parts = try watchLiveParts()
        defer { parts.session.stop() }
        parts.sound.refusal = "no_microphone"
        parts.start()
        try await waitUntil { parts.call.phase == .over("no_microphone") }
        XCTAssertEqual(parts.count("guest.live"), 0)
        XCTAssertTrue(parts.sound.stopped)
        try await waitUntil { parts.holds == [true, false] }
    }

    /// Refused here before anything is asked or heard: a host that can't carry it, Live off, or another call on.
    @MainActor
    func testWatchLiveCallIsRefusedWhereItCantBe() async throws {
        for (features, live) in [(["watch"], true), (["watch", "watch-live"], false)] {
            let parts = try watchLiveParts(features: features, live: live)
            parts.start()
            XCTAssertEqual(parts.call.phase, .over("live_off"))
            XCTAssertTrue(parts.mailbox.kinds.isEmpty)
            XCTAssertFalse(parts.sound.started)
            parts.session.stop()
        }
        let parts = try watchLiveParts()
        defer { parts.session.stop() }
        parts.mayStart = false
        parts.start()
        XCTAssertEqual(parts.call.phase, .over("other_call"))
        XCTAssertTrue(parts.mailbox.kinds.isEmpty)
        XCTAssertFalse(parts.sound.started)
    }

    /// The wearer's own call ends the guest's, and the owner's Hermes hears of it.
    @MainActor
    func testTheWearersOwnCallEndsTheGuestCall() async throws {
        let parts = try watchLiveParts()
        defer { parts.session.stop() }
        try await onWatchCall(parts)
        XCTAssertTrue(WatchGuestLiveCall.isAnyOn)
        WatchGuestLiveCall.makeWay()
        XCTAssertEqual(parts.call.phase, .over("replaced"))
        XCTAssertFalse(WatchGuestLiveCall.isAnyOn)
        XCTAssertTrue(parts.sound.stopped)
        XCTAssertTrue(parts.line.closed)
        try await waitUntil { parts.count("guest.live.end") == 1 && parts.holds == [true, false] }
    }

    /// What the voice hands over goes as the guest's own turn, once, with the words heard.
    @MainActor
    func testWatchLiveRequestGoesOverTheGuestLaneOnce() async throws {
        let parts = try watchLiveParts()
        defer { parts.call.end(); parts.session.stop() }
        try await onWatchCall(parts)
        try parts.line.event(["type": "session.input_transcript.delta", "delta": "Will it rain tomorrow?"])
        for _ in 0..<2 {
            try parts.line.event(["type": "session.delegation.created", "delegation": ["id": "item_1", "target": "client"]])
        }
        try await waitUntil { parts.call.sent }
        let turns = parts.mailbox.bodies("guest.live.turn")
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns.first?["text"]?.string, "Will it rain tomorrow?")
        XCTAssertEqual(turns.first?["delegation"]?.string, "item_1")
        XCTAssertEqual(turns.first?["call"]?.string, parts.call.id)
    }

    /// The voice never says that something waits for a tap: the wrist is told, once, and the call goes on.
    @MainActor
    func testWatchLiveCallTellsTheWristOfAnApprovalOnce() async throws {
        let parts = try watchLiveParts()
        defer { parts.call.end(); parts.session.stop() }
        parts.owner.needsOK = true
        try await onWatchCall(parts)
        try parts.line.event(["type": "session.input_transcript.delta", "delta": "Email Mei"])
        try parts.line.event(["type": "session.delegation.created", "delegation": ["id": "item_1", "target": "client"]])
        try await waitUntil { parts.attention == 1 }
        // Several more looks at the same prompt.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(parts.attention, 1)
        XCTAssertEqual(parts.needsOK, true)
        XCTAssertEqual(parts.call.phase, .on)
        XCTAssertFalse(parts.mailbox.kinds.contains("guest.answer"))
    }

    /// The request outlives the call, and so does what it asks.
    @MainActor
    func testWatchLiveCallTellsTheWristOfAQuestionAfterTheCall() async throws {
        let parts = try watchLiveParts()
        defer { parts.session.stop() }
        try await onWatchCall(parts)
        try parts.line.event(["type": "session.input_transcript.delta", "delta": "Email Mei"])
        try parts.line.event(["type": "session.delegation.created", "delegation": ["id": "item_1", "target": "client"]])
        try await waitUntil { parts.call.sent }
        parts.call.end()
        XCTAssertEqual(parts.attention, 0)
        let turn = try XCTUnwrap(parts.mailbox.bodies("guest.live.turn").first?["turn"])
        try parts.mailbox.deliver(kind: "guest.prompt", body: .obj([
            "turn": turn, "n": .int(0), "prompt": .string("p1"), "kind": .string("clarify"),
            "text": .string("Which Mei?"), "choices": .array([]),
        ]), link: "dev_owner")
        try await waitUntil { parts.attention == 1 }
        // A question is the iPhone's to answer: nothing to OK here.
        XCTAssertEqual(parts.needsOK, false)
    }

    /// A drop comes back to the same call over a new stream: no second call is made.
    @MainActor
    func testWatchLiveCallComesBackToTheSameCall() async throws {
        let parts = try watchLiveParts()
        defer { parts.call.end(); parts.session.stop() }
        try await onWatchCall(parts)
        let first = parts.line
        first.onEvent?("close", ["code": 1006])
        XCTAssertEqual(parts.call.phase, .reconnecting)
        try await waitUntil { parts.lines.count == 2 }
        try parts.line.start()
        XCTAssertEqual(parts.call.phase, .on)
        XCTAssertNotEqual(parts.line.streamID, first.streamID)
        XCTAssertEqual(parts.count("guest.live"), 1)
    }

    /// A renewed link can refuse the Watch until the host is on it: tried again and again, the host asked once.
    @MainActor
    func testWatchLiveCallKeepsTryingARefusedLink() async throws {
        let parts = try watchLiveParts(checkIn: .seconds(60))
        defer { parts.call.end(); parts.session.stop() }
        try await onWatchCall(parts)
        for tries in 2...6 {
            parts.line.onEvent?("close", ["code": 4503])
            try await waitUntil { parts.lines.count == tries }
        }
        try parts.line.start()
        XCTAssertEqual(parts.call.phase, .on)
        XCTAssertEqual(parts.count("guest.live"), 1)
        try await waitUntil { parts.count("guest.live.on") == 1 }
    }

    /// Sound at a rate the Watch can't play or record: over, saying so, rather than a call nobody hears.
    @MainActor
    func testWatchLiveCallRefusesSoundItCantPlay() async throws {
        for (input, output) in [(24_000, 24_000), (16_000, 16_000)] {
            let parts = try watchLiveParts()
            parts.start()
            try await waitUntil { !parts.lines.isEmpty }
            parts.line.onEvent?("open", [:])
            try parts.line.give(Data(#"{"type":"started","engine":"gpt_live","input_rate":\#(input),"output_rate":\#(output),"events":"ga"}"#.utf8), .control)
            XCTAssertEqual(parts.call.phase, .over("audio_format"))
            parts.session.stop()
        }
    }

    /// "Hang", handed over before its last word: never a request.
    @MainActor
    func testWatchLiveCallNeverHandsOverTheStartOfAHangUp() async throws {
        let parts = try watchLiveParts()
        defer { parts.call.end(); parts.session.stop() }
        try await onWatchCall(parts)
        try parts.line.event(["type": "session.input_transcript.delta", "delta": "Hang"])
        try parts.line.event(["type": "session.delegation.created", "delegation": ["id": "item_1", "target": "client"]])
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(parts.count("guest.live.turn"), 0)
        XCTAssertEqual(parts.call.phase, .on)
    }

    /// Away longer than the owner's Hermes waits: over, and the sound is let go.
    @MainActor
    func testWatchLiveCallGivesUpWhenAwayTooLong() async throws {
        let parts = try watchLiveParts()
        defer { parts.session.stop() }
        try await onWatchCall(parts)
        parts.line.onEvent?("close", ["code": 1006])
        parts.now = 41
        try await waitUntil { parts.call.phase == .over("lost") }
        XCTAssertTrue(parts.sound.stopped)
        try await waitUntil { parts.count("guest.live.end") == 1 }
    }

    /// The relay's grant was renewed: the same call goes on over the new link.
    @MainActor
    func testWatchLiveCallMovesToARenewedLink() async throws {
        let parts = try watchLiveParts()
        defer { parts.call.end(); parts.session.stop() }
        try await onWatchCall(parts)
        let old = parts.line
        parts.owner.grant = "grant-2"
        try old.give(GuestJSON.obj(["type": .string("moved"), "audio": Self.watchAudio("grant-2")]).encoded(), .control)
        XCTAssertEqual(parts.lines.count, 2)
        XCTAssertTrue(old.closed)
        try parts.line.start()
        XCTAssertEqual(parts.line.audio.grantID, "grant-2")
        XCTAssertEqual(parts.call.phase, .on)
        XCTAssertEqual(parts.count("guest.live"), 1)
    }

    /// The owner ended the guest's access, or the call: the microphone goes at once.
    @MainActor
    func testWatchLiveCallEndsWithAccessOrTheCall() async throws {
        let revoked = try watchLiveParts()
        try await onWatchCall(revoked)
        try revoked.mailbox.deliver(kind: "guest.revoked", body: .obj([:]), link: "dev_owner")
        try await waitUntil { revoked.call.phase == .over("revoked") }
        XCTAssertTrue(revoked.sound.stopped)
        XCTAssertTrue(revoked.line.closed)

        let over = try watchLiveParts()
        defer { over.session.stop() }
        try await onWatchCall(over)
        try over.mailbox.deliver(kind: "guest.live.over", body: .obj(["call": .string(over.call.id), "reason": .string("live_off")]), link: "dev_owner")
        try await waitUntil { over.call.phase == .over("live_off") }
        XCTAssertTrue(over.sound.stopped)
        // It ended there: nothing more to tell.
        XCTAssertEqual(over.count("guest.live.end"), 0)
    }

    /// A link this Watch can't trust is never opened.
    func testWatchLiveAudioMustBeEncryptedAndWhole() {
        XCTAssertNotNil(WatchGuestLiveAudio(json: Self.watchAudio("g")))
        XCTAssertNil(WatchGuestLiveAudio(json: Self.watchAudio("g", url: "ws://push.example/v1/watch-audio/g/watch")))
        XCTAssertNil(WatchGuestLiveAudio(json: Self.watchAudio("")))
        XCTAssertNil(WatchGuestLiveAudio(json: nil))
    }

    /// With the wrist down a call keeps its owner's session, and only that one.
    @MainActor
    func testAWatchCallKeepsItsSessionInTheBackground() async throws {
        let clock = GuestTestClock()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "guest-watch-" + UUID().uuidString))
        let store = GuestAccessStore(defaults: defaults)
        XCTAssertTrue(store.save(try Self.access(owner: "owner", name: "Eric")))
        XCTAssertTrue(store.save(try Self.access(owner: "stranger", name: "Ana")))
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: try Self.keys("guest"))
        let guests = WatchGuests(store: store, mailbox: { _ in mailbox }, defaults: defaults, now: { clock.now })
        guests.becameActive()
        let calling = try XCTUnwrap(guests.sessions[try Self.keys("owner").inbox])
        let other = try XCTUnwrap(guests.sessions[try Self.keys("stranger").inbox])
        guests.hold(calling.access.ownerInbox, true)
        guests.wentToBackground()
        XCTAssertTrue(calling.isLive)
        XCTAssertFalse(other.isLive)
        guests.hold(calling.access.ownerInbox, false)
        XCTAssertFalse(calling.isLive)
    }
}
