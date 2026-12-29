//
//  GuestAccessTests+CarPlay.swift
//  ConduitTests
//
//  Guest access on CarPlay (stage 7): picking a shared bot in the car and
//  the Classic call with it, over the real sealed lane and a fake owner.
//

import CarPlay
import XCTest
@testable import Conduit

@MainActor
private final class CarVoice: OnDeviceSpeechSynthesizing {
    private(set) var spoken: [String] = []
    func speak(_ text: String, language: String?, onAudio: @escaping @MainActor (Data, Double) -> Void,
               onDone: @escaping @MainActor () -> Void) {
        spoken.append(text)
        Task { @MainActor in
            onAudio(Data([1, 0]), 22_050)
            onDone()
        }
    }
    func stop() {}
}

/// The guest's side of the car, with one or two owners behind it.
@MainActor
private final class Car {
    let app: GuestApp
    let mailbox: GuestFakeOwnerMailbox
    let session: GuestSession
    let spy = InterfacingSpy()
    let voice = CarVoice()
    private(set) var captures: [MockCapture] = []
    private(set) var announced: [String] = []
    private(set) var readoutStops = 0
    private(set) var states: [CarPlayVoiceState] = []
    var words = "Dinner?"
    var allowed = true
    private(set) var guest: CarPlayGuestCoordinator!

    init(app: GuestApp, mailbox: GuestFakeOwnerMailbox, session: GuestSession) {
        self.app = app
        self.mailbox = mailbox
        self.session = session
        guest = CarPlayGuestCoordinator(
            app: app,
            makeCall: { [unowned self] in
                GuestClassicCall(makeCapture: {
                    let mic = MockCapture(permissionGranted: true)
                    self.captures.append(mic)
                    return mic
                }, recognition: MockDeviceTranscriber(transcript: self.words), makeSynthesizer: { self.voice }, playback: MockPlayback(),
                   allowed: { self.allowed })
            },
            readout: { [unowned self] in self.announced.append($0) }, stopReadout: { [unowned self] in self.readoutStops += 1 }, earconPlayer: { _ in })
        guest.stateActivator = { [unowned self] in self.states.append($1) }
        guest.resumeAfterInterruptionDelay = .milliseconds(1)
    }

    /// Microphones open now.
    var live: Int { captures.filter { $0.startCount > 0 && $0.stopCount == 0 }.count }

    /// A tap on a button of the voice screen, the way the factory routes the car's own.
    func tap(_ button: CarPlayVoiceButton, of handlers: CarPlayVoiceActionHandlers? = nil) {
        CarPlayVoiceTemplateFactory.tapped(button, handlers: handlers ?? guest.handlers())
    }

    var bots: [SharedBotListing] { CarPlayGuestCoordinator.shared(in: app) }

    func pick(_ id: String = "furina") throws {
        guest.tapped(.bot(try XCTUnwrap(bots.first { $0.guest.bot == id })))
    }

    /// Words, then the quiet that ends them.
    func speak() {
        guard let mic = captures.last else { return XCTFail("no microphone open") }
        let now = Date()
        mic.emit(level: 0.2, at: now.addingTimeInterval(1))
        mic.emit(level: 0.001, at: now.addingTimeInterval(2))
        mic.emit(level: 0.001, at: now.addingTimeInterval(3))
    }
}

extension GuestAccessTests {
    private static let marker = String(repeating: "a", count: 64)

    private static func roster(_ opened: RoomEnvelope.Opened, _ bots: [String]) -> [(String, GuestJSON)] {
        ok(opened, .obj(["bots": .array(bots.map { .obj(["id": .string($0), "name": .string($0.capitalized)]) }), "classic": .string(marker)]))
    }

    private static func host(bots: [String] = ["furina"], _ turn: @escaping (GuestJSON) -> [(String, GuestJSON)])
        -> (RoomEnvelope.Opened) -> [(String, GuestJSON)] {
        { opened in
            if opened.kind == "guest.bots" { return roster(opened, bots) }
            guard opened.kind == "guest.classic", let id = opened.body["turn"] else { return [] }
            return ok(opened, .obj(["turn": id, "chat": .string("c_car")])) + turn(id)
        }
    }

    private static func says(_ text: String) -> (GuestJSON) -> [(String, GuestJSON)] {
        { [("guest.done", .obj(["turn": $0, "n": .int(0), "part": .int(0), "parts": .int(1), "text": .string(text), "usage": .obj([:])]))] }
    }

    @MainActor
    private func car(respond: @escaping (RoomEnvelope.Opened) -> [(String, GuestJSON)] = GuestAccessTests.host(GuestAccessTests.says("Hello"))) throws -> Car {
        let access = try Self.access()
        let store = GuestAccessStore()
        XCTAssertTrue(store.save(access))
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: .real(), guest: access.keys)
        mailbox.respond = respond
        let root = Self.tempRoot()
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, downloadsRoot: root.appendingPathComponent("downloads"),
                           uploadsRoot: root.appendingPathComponent("uploads"))
        app.refresh()
        let car = Car(app: app, mailbox: mailbox, session: try XCTUnwrap(app.session(ownerInbox: access.ownerInbox)))
        addTeardownBlock { @MainActor in
            car.guest.hide(endsDrive: true)
            for session in app.sessions.values { session.stop() }
            try? FileManager.default.removeItem(at: root)
        }
        return car
    }

    /// Connecting shows who shares what, and nothing else happens until a bot is picked.
    @MainActor
    func testTheCarListsSharedBotsAndStartsNothingByItself() async throws {
        let car = try car()
        car.guest.show(on: car.spy)
        XCTAssertEqual(car.guest.surface, .list)
        XCTAssertTrue(car.spy.templates.last is CPListTemplate)
        XCTAssertFalse(car.bots.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(car.captures.isEmpty)
        XCTAssertTrue(car.mailbox.bodies("guest.classic").isEmpty)
        XCTAssertNil(car.guest.call)
    }

    /// A pick talks to that bot in a new chat, reads its answer and listens again, all from the car.
    @MainActor
    func testAPickInTheCarTalksAndHearsTheAnswer() async throws {
        let car = try car()
        car.guest.show(on: car.spy)
        try car.pick()
        XCTAssertEqual(car.guest.surface, .voice)
        try await waitUntil { car.guest.call?.phase == .listening && car.guest.shownState == .listening }
        car.speak()
        try await waitUntil { car.voice.spoken == ["Hello"] && car.captures.count == 2 }
        XCTAssertEqual(car.mailbox.bodies("guest.classic").count, 1)
        XCTAssertEqual(car.guest.model?.chat, "c_car")
        // The names of the bot and the owner are all the car's screen gets.
        XCTAssertEqual(car.guest.picked?.botName, car.bots.first?.botName)

        // End goes back to the list, where that chat can go on.
        car.guest.end()
        XCTAssertEqual(car.guest.surface, .list)
        XCTAssertNil(car.guest.call)
        let chat = car.guest.model
        try await waitUntil { chat?.runningTurn == nil }
        car.guest.tapped(.goOn(try XCTUnwrap(car.guest.picked)))
        XCTAssertTrue(car.guest.model === chat)
    }

    /// CarPlay lets a voice app record only alongside its voice screen.
    @MainActor
    func testTheMicrophoneWaitsForTheVoiceScreen() async throws {
        let car = try car()
        car.spy.completesImmediately = false
        car.guest.show(on: car.spy)
        try car.pick()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(car.captures.isEmpty)
        car.spy.completeParkedInstall()
        try await waitUntil { car.guest.call?.phase == .listening }

        // A voice screen the car refused starts no call.
        car.guest.end()
        car.captures.last?.stop()
        let opened = car.captures.count
        try car.pick()
        car.spy.completeParkedInstall(success: false)
        try await waitUntil { car.guest.surface == .list }
        XCTAssertEqual(car.captures.count, opened)
    }

    /// Taken back in the call: it ends, says so, and offers no other bot in its place.
    @MainActor
    func testABotTakenBackEndsTheCarsCall() async throws {
        let car = try car(respond: Self.host(bots: ["furina", "mei"], Self.says("Hello")))
        await car.session.refreshBots()
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.call?.phase == .listening }
        car.mailbox.respond = Self.host(bots: ["mei"], Self.says("Hello"))
        await car.session.refreshBots()
        try await waitUntil { car.guest.shownState == .error }
        XCTAssertFalse(car.guest.isInCall)
        car.guest.listen()
        XCTAssertEqual(car.guest.surface, .list)
        XCTAssertNil(car.guest.call)
        XCTAssertEqual(car.bots.map(\.guest.bot), ["mei"])
        XCTAssertTrue(car.mailbox.bodies("guest.classic").isEmpty)
    }

    /// A row from before the bot was taken back and shared again starts nothing.
    @MainActor
    func testAnOldRowNeverReachesALaterSharing() async throws {
        let car = try car(respond: Self.host(bots: ["furina", "mei"], Self.says("Hello")))
        await car.session.refreshBots()
        car.guest.show(on: car.spy)
        let old = try XCTUnwrap(car.bots.first { $0.guest.bot == "furina" })
        car.mailbox.respond = Self.host(bots: ["mei"], Self.says("Hello"))
        await car.session.refreshBots()
        car.mailbox.respond = Self.host(bots: ["mei", "furina"], Self.says("Hello"))
        await car.session.refreshBots()
        XCTAssertNotEqual(car.bots.first { $0.guest.bot == "furina" }?.guest, old.guest)
        car.guest.tapped(.bot(old))
        XCTAssertEqual(car.guest.surface, .list)
        XCTAssertNil(car.guest.call)
        XCTAssertTrue(car.captures.isEmpty)
    }

    /// An approval is never answered in the car: it says once that the phone has it.
    @MainActor
    func testAnApprovalWaitsForThePhone() async throws {
        let car = try car(respond: Self.host { [("guest.prompt", .obj([
            "turn": $0, "n": .int(0), "prompt": .string("p1"), "kind": .string("approval"),
            "text": .string("Delete the list?"), "choices": .array([.string("once"), .string("deny")])]))] })
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.call?.phase == .listening }
        car.speak()
        try await waitUntil { !car.announced.isEmpty }
        let name = try XCTUnwrap(car.guest.picked?.botName)
        XCTAssertEqual(car.announced, [CarPlayGuestCoordinator.promptWords(bot: name)])
        XCTAssertFalse(car.announced[0].contains("Delete"))
        XCTAssertEqual(car.guest.shownState, .processing)
        XCTAssertTrue(car.mailbox.bodies("guest.answer").isEmpty)
        XCTAssertEqual(car.captures.count, 1, "no microphone for the answer")
    }

    /// The phone leaves the car: the microphone goes, and what was tapped or resumes late does nothing.
    @MainActor
    func testLeavingTheCarEndsTheCallAndDropsStaleTaps() async throws {
        let car = try car()
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        let old = car.guest.handlers()
        car.guest.audioInterrupted()
        car.guest.audioGivenBack()
        car.guest.hide(endsDrive: true)
        XCTAssertNil(car.guest.call)
        XCTAssertNil(car.guest.model)
        let opened = car.captures.count

        let next = InterfacingSpy()
        car.guest.show(on: next)
        old.startListening()
        old.endConversation()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(car.guest.surface, .list)
        XCTAssertEqual(car.captures.count, opened)
        XCTAssertFalse(CarPlayGuestRow.rows(bots: car.bots, continuing: nil, hasOwnHome: false, limit: 12).contains { if case .goOn = $0 { true } else { false } })
    }

    /// Siri or a phone call cuts the call off; it listens again once the sound is given back.
    @MainActor
    func testTheCarsCallListensAgainAfterAnInterruption() async throws {
        let car = try car()
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.captures.last?.emitInterrupted()
        try await waitUntil { car.guest.shownState == .ready }
        XCTAssertTrue(car.guest.isInCall, "a sign-in meanwhile doesn't take the screen")
        car.guest.audioGivenBack()
        try await waitUntil { car.guest.shownState == .listening && car.captures.count == 2 }

        // Without that advice from iOS it waits for Listen.
        car.guest.audioInterrupted()
        try await waitUntil { car.guest.shownState == .ready }
        car.guest.audioGivenBack(shouldResume: false)
        XCTAssertFalse(car.guest.isInCall)
        // Nor does a later interruption bring that one back.
        car.guest.audioInterrupted()
        car.guest.audioGivenBack()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(car.captures.count, 2)
        car.guest.listen()
        try await waitUntil { car.guest.shownState == .listening && car.captures.count == 3 }

        // A failure of its own says so, and an interruption after it brings nothing back.
        car.mailbox.respond = Self.host { [("guest.failed", .obj(["turn": $0, "n": .int(0), "code": .string("bot_failed")]))] }
        car.speak()
        try await waitUntil { car.guest.shownState == .error }
        car.guest.audioInterrupted()
        car.guest.audioGivenBack()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(car.captures.count, 3)
    }

    /// The answer comes while Siri has the sound: it isn't read over it and no microphone opens
    /// until the sound is back. A failure of the bot's own is still a failure.
    @MainActor
    func testNothingOpensWhileAnotherAppHasTheSound() async throws {
        for fails in [false, true] {
            let car = try car(respond: Self.host { _ in [] })
            car.guest.show(on: car.spy)
            try car.pick()
            try await waitUntil { car.guest.shownState == .listening }
            car.speak()
            try await waitUntil { car.guest.call?.phase == .waiting && car.guest.model?.runningTurn != nil }
            car.guest.audioInterrupted()
            XCTAssertEqual(car.guest.call?.phase, .waiting)
            let turn = try XCTUnwrap(car.mailbox.bodies("guest.classic").first?["turn"])
            let failed: GuestJSON = .obj(["turn": turn, "n": .int(0), "code": .string("bot_failed")])
            let end: [(String, GuestJSON)] = fails ? [("guest.failed", failed)] : Self.says("Hello")(turn)
            try car.mailbox.deliver(kind: end[0].0, body: end[0].1, link: "dev_owner")
            try await waitUntil { car.guest.shownState == (fails ? .error : .ready) }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(car.captures.count, 1)
            XCTAssertTrue(car.voice.spoken.isEmpty)
            car.guest.audioGivenBack()
            if fails {
                try await Task.sleep(for: .milliseconds(50))
                XCTAssertEqual(car.captures.count, 1)
            } else {
                try await waitUntil { car.guest.shownState == .listening && car.captures.count == 2 }
            }
            car.guest.hide(endsDrive: true)
        }
    }

    /// iOS says not to go on while the bot still works: its answer opens nothing, now or after a later interruption.
    @MainActor
    func testADeclinedResumeHoldsTheAnswerBack() async throws {
        let car = try car(respond: Self.host { _ in [] })
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.speak()
        try await waitUntil { car.guest.call?.phase == .waiting && car.guest.model?.runningTurn != nil }
        car.guest.audioInterrupted()
        car.guest.audioGivenBack(shouldResume: false)
        let turn = try XCTUnwrap(car.mailbox.bodies("guest.classic").first?["turn"])
        let done = Self.says("Hello")(turn)
        try car.mailbox.deliver(kind: done[0].0, body: done[0].1, link: "dev_owner")
        try await waitUntil { car.guest.shownState == .ready }
        car.guest.audioInterrupted()
        car.guest.audioGivenBack()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(car.captures.count, 1)
        XCTAssertTrue(car.voice.spoken.isEmpty, "never handed to the voice")
        XCTAssertEqual(car.guest.shownState, .ready)
    }

    /// Siri again right after Siri: the first one's resume doesn't open the microphone over the second.
    @MainActor
    func testASecondInterruptionHoldsTheResumeBack() async throws {
        let car = try car()
        car.guest.resumeAfterInterruptionDelay = .milliseconds(100)
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.guest.audioInterrupted()
        car.guest.audioGivenBack()
        car.guest.audioInterrupted()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(car.captures.count, 1)
        XCTAssertEqual(car.guest.shownState, .ready)
        car.guest.audioGivenBack()
        try await waitUntil { car.guest.shownState == .listening && car.captures.count == 2 }
    }

    /// Siri between the tap on a bot and its voice screen: the call starts once the sound is back.
    @MainActor
    func testAnInterruptionBeforeTheScreenHoldsTheStart() async throws {
        for resumes in [true, false] {
            let car = try car()
            car.spy.completesImmediately = false
            car.guest.show(on: car.spy)
            try car.pick()
            car.guest.audioInterrupted()
            car.spy.completeParkedInstall()
            try await waitUntil { car.guest.shownState == .ready }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(car.captures.isEmpty)
            XCTAssertEqual(car.guest.surface, .voice)
            car.spy.completesImmediately = true
            car.guest.audioGivenBack(shouldResume: resumes)
            if resumes {
                try await waitUntil { car.guest.shownState == .listening && car.captures.count == 1 }
            } else {
                try await Task.sleep(for: .milliseconds(50))
                XCTAssertTrue(car.captures.isEmpty)
            }
            car.guest.hide(endsDrive: true)
        }
    }

    /// The answer comes during an interruption that ends while the call still checks its access: unread, and it listens again.
    @MainActor
    func testAnAnswerFromAnInterruptionStaysUnreadAfterIt() async throws {
        let car = try car(respond: Self.host { _ in [] })
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.speak()
        try await waitUntil { car.guest.call?.phase == .waiting && car.guest.model?.runningTurn != nil }
        car.guest.audioInterrupted()
        car.mailbox.sendDelay = 0.6
        let turn = try XCTUnwrap(car.mailbox.bodies("guest.classic").first?["turn"])
        let done = Self.says("Hello")(turn)
        try car.mailbox.deliver(kind: done[0].0, body: done[0].1, link: "dev_owner")
        try await waitUntil { car.guest.model?.runningTurn == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(car.guest.call?.phase, .waiting, "still checking")
        car.guest.audioGivenBack()
        car.mailbox.sendDelay = 0
        try await waitUntil { car.guest.shownState == .listening && car.captures.count == 2 }
        XCTAssertTrue(car.voice.spoken.isEmpty)
    }

    /// The answer lands during an interruption while its request still waits for its receipt: unread, though the
    /// sound is back before the call gets to it.
    @MainActor
    func testAnAnswerWaitingForItsReceiptStaysUnread() async throws {
        let car = try car(respond: { $0.kind == "guest.classic" ? [] : Self.host { _ in [] }($0) })
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.speak()
        try await waitUntil { !car.mailbox.bodies("guest.classic").isEmpty }
        car.guest.audioInterrupted()
        let sent = try XCTUnwrap(car.mailbox.sent.last { $0.opened.kind == "guest.classic" }).opened
        let turn = try XCTUnwrap(sent.body["turn"])
        let id = try XCTUnwrap(turn.string)
        let done = Self.says("Hello")(turn)
        try car.mailbox.deliver(kind: done[0].0, body: done[0].1, link: "dev_owner")
        try await waitUntil { car.session.transcripts[id]?.state.isClosed == true }
        car.guest.audioGivenBack()
        for (kind, body) in Self.ok(sent, .obj(["turn": turn, "chat": .string("c_car")])) {
            try car.mailbox.deliver(kind: kind, body: body, link: "dev_owner")
        }
        try await waitUntil { car.guest.shownState == .listening && car.captures.count == 2 }
        XCTAssertTrue(car.voice.spoken.isEmpty)
    }

    /// iOS says not to go on while the bot works, and a later interruption may: the first still holds until Listen.
    @MainActor
    func testADeclinedResumeOutlastsALaterInterruption() async throws {
        let car = try car(respond: Self.host { _ in [] })
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.speak()
        try await waitUntil { car.guest.call?.phase == .waiting && car.guest.model?.runningTurn != nil }
        car.guest.audioInterrupted()
        car.guest.audioGivenBack(shouldResume: false)
        car.guest.audioInterrupted()
        car.guest.audioGivenBack()
        let turn = try XCTUnwrap(car.mailbox.bodies("guest.classic").first?["turn"])
        let done = Self.says("Hello")(turn)
        try car.mailbox.deliver(kind: done[0].0, body: done[0].1, link: "dev_owner")
        try await waitUntil { car.guest.shownState == .ready }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(car.captures.count, 1)
        XCTAssertTrue(car.voice.spoken.isEmpty)
        XCTAssertFalse(car.guest.isInCall)
        car.guest.listen()
        try await waitUntil { car.guest.shownState == .listening && car.captures.count == 2 }
    }

    /// Siri while the list is up: a bot picked then waits for the sound too, or for Listen.
    @MainActor
    func testAPickDuringAnInterruptionWaitsForTheSound() async throws {
        for taps in [false, true] {
            let car = try car()
            car.guest.show(on: car.spy)
            car.guest.audioInterrupted()
            try car.pick()
            try await waitUntil { car.guest.shownState == .ready }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(car.captures.isEmpty)
            if taps { car.guest.listen() } else { car.guest.audioGivenBack() }
            try await waitUntil { car.guest.shownState == .listening && car.captures.count == 1 }
            car.guest.hide(endsDrive: true)
        }
    }

    /// iOS tells of an interruption once: one that began before a look at the driver's own tabs, or during it,
    /// still holds a bot picked after. The next drive starts without it.
    @MainActor
    func testAnInterruptionOutlastsTheDriversOwnTabs() async throws {
        for beganHidden in [false, true] {
            let car = try car()
            car.guest.show(on: car.spy)
            if !beganHidden { AudioSessionInterruption.began.post() }
            car.guest.hide()
            if beganHidden { AudioSessionInterruption.began.post() }
            car.guest.show(on: car.spy)
            try car.pick()
            try await waitUntil { car.guest.shownState == .ready }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(car.captures.isEmpty)
            AudioSessionInterruption.ended(shouldResume: true).post()
            try await waitUntil { car.guest.shownState == .listening && car.captures.count == 1 }

            AudioSessionInterruption.began.post()
            car.guest.hide(endsDrive: true)
            car.guest.show(on: car.spy)
            try car.pick()
            try await waitUntil { car.guest.shownState == .listening && car.captures.count == 2 }
            car.guest.hide(endsDrive: true)
        }
    }

    /// A button of an earlier pick's screen, handled late, leaves the next pick's call alone.
    @MainActor
    func testAnEarlierPicksButtonsLeaveTheNextCallAlone() async throws {
        let car = try car()
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        let old = car.guest.handlers()
        car.guest.end()
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening && car.captures.count == 2 }
        let call = car.guest.call
        car.tap(.mute, of: old)
        old.endConversation()
        XCTAssertTrue(car.guest.call === call)
        XCTAssertEqual(car.guest.call?.phase, .listening)
        car.guest.handlers().endConversation()
        XCTAssertEqual(car.guest.surface, .list)
    }

    /// By itself the call only goes on in its own chat: one busy with words from the phone waits for Listen.
    @MainActor
    func testAResumeNeverMovesToAnotherChat() async throws {
        let car = try car(respond: Self.host { _ in [] })
        car.guest.resumeAfterInterruptionDelay = .milliseconds(200)
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        let chat = try XCTUnwrap(car.guest.model)
        car.guest.audioInterrupted()
        car.guest.audioGivenBack()
        let typed = Task { await chat.send("From the phone") }
        defer { typed.cancel() }
        try await waitUntil { chat.sending || chat.runningTurn != nil }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(car.guest.model === chat)
        XCTAssertEqual(car.captures.count, 1)
        XCTAssertEqual(car.guest.shownState, .ready)
        XCTAssertFalse(car.guest.isInCall)
    }

    /// The car refuses the list after End: it's asked again, and a tap on the old screen asks too.
    @MainActor
    func testARefusedListIsAskedForAgain() async throws {
        let car = try car()
        car.guest.listRetryDelay = .milliseconds(1)
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        let old = car.guest.handlers()
        car.spy.homeRootSucceeds = false
        let before = car.spy.homeRootCount
        car.guest.end()
        try await waitUntil { car.spy.homeRootCount == before + 2 }
        XCTAssertFalse(car.guest.isListPresented)
        car.spy.homeRootSucceeds = true
        old.endConversation()
        try await waitUntil { car.guest.isListPresented }
        XCTAssertEqual(car.spy.homeRootCount, before + 3)
        XCTAssertNil(car.guest.call)
    }

    /// The voice screen tells two owners' bots of one name apart, also when CarPlay cuts the title.
    @MainActor
    func testTheCarsTitleKeepsTheOwner() {
        func title(_ bot: String, _ owner: String) -> String {
            CarPlayGuestCoordinator.title(SharedBotListing(guest: ShareDraftGuest(owner: "o", bot: "b", share: "s"), ownerName: owner, botName: bot))
        }
        XCTAssertEqual(title("Furina", "Eric"), "Furina · Eric")
        let long = title("Furina of the Fontaine Court", "Eric's living room Hermes")
        XCTAssertEqual(CarPlayVoiceState.shortenedChatTitle(long), long)
        XCTAssertTrue(long.contains(" · Eric"))
        // All through the call, not on Ready alone; the owner's own screens keep their titles.
        var controls = CarPlayVoiceControls.initial
        controls.chatTitle = "Furina · Eric"
        for state in [CarPlayVoiceState.listening, .processing, .responding] {
            XCTAssertEqual(state.titleVariants(controls: controls), state.titleVariants)
        }
        controls.guest = CarPlayGuestTexts(processing: "Needs you")
        for state in [CarPlayVoiceState.ready, .listening, .processing, .responding] {
            XCTAssertTrue(state.titleVariants(controls: controls).contains { $0.hasSuffix("Furina · Eric") }, state.rawValue)
        }
        XCTAssertEqual(CarPlayVoiceState.processing.titleVariants(controls: controls).first, "Needs you")
    }

    /// Continue whose chat can't go on any more starts nothing, rather than a new chat.
    @MainActor
    func testAnOldContinueNeverStartsAnotherChat() async throws {
        let car = try car(respond: Self.host { _ in [] })
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.speak()
        try await waitUntil { car.guest.model?.runningTurn != nil }
        car.guest.end()
        let chat = car.guest.model
        car.guest.tapped(.goOn(try XCTUnwrap(car.guest.picked)))
        XCTAssertEqual(car.guest.surface, .list)
        XCTAssertNil(car.guest.call)
        XCTAssertTrue(car.guest.model === chat)
    }

    /// The turn fails while the car says that a prompt waits: it stops saying so.
    @MainActor
    func testAFailureStopsThePromptAnnouncement() async throws {
        let car = try car(respond: Self.host { [("guest.prompt", .obj([
            "turn": $0, "n": .int(0), "prompt": .string("p1"), "kind": .string("approval"),
            "text": .string("Delete the list?"), "choices": .array([.string("once"), .string("deny")])]))] })
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.speak()
        try await waitUntil { !car.announced.isEmpty }
        let stops = car.readoutStops
        let turn = try XCTUnwrap(car.mailbox.bodies("guest.classic").first?["turn"])
        try car.mailbox.deliver(kind: "guest.failed", body: .obj(["turn": turn, "n": .int(1), "code": .string("bot_failed")]), link: "dev_owner")
        try await waitUntil { car.guest.shownState == .error }
        XCTAssertEqual(car.readoutStops, stops + 1)
    }

    /// End while the bot still works: Continue comes once its answer is in, with whose bot it is,
    /// and lasts the drive, also past a look at the driver's own tabs.
    @MainActor
    func testContinueComesWithTheAnswerAndLastsTheDrive() async throws {
        let car = try car(respond: Self.host { _ in [] })
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.speak()
        try await waitUntil { car.guest.model?.runningTurn != nil }
        car.guest.end()
        func continues() -> CPListItem? {
            car.guest.list?.sections.flatMap(\.items).compactMap { $0 as? CPListItem }
                .first { $0.detailText?.hasPrefix(AppLocalization.string("Continue")) == true }
        }
        XCTAssertNil(continues())
        let turn = try XCTUnwrap(car.mailbox.bodies("guest.classic").first?["turn"])
        let done = try XCTUnwrap(Self.says("Hello")(turn).first)
        try car.mailbox.deliver(kind: done.0, body: done.1, link: "dev_owner")
        try await waitUntil { continues() != nil }
        let owner = try XCTUnwrap(car.guest.picked?.ownerName)
        XCTAssertTrue(continues()?.detailText?.contains(owner) == true)

        car.guest.hide()
        car.guest.show(on: car.spy)
        XCTAssertNotNil(continues())
        car.guest.hide(endsDrive: true)
        car.guest.show(on: car.spy)
        XCTAssertNil(continues())
    }

    /// The car asks for the bots itself: no phone screen does it during a drive.
    @MainActor
    func testTheCarReadsWhatIsSharedNow() async throws {
        let car = try car(respond: Self.host(bots: ["mei"], Self.says("Hello")))
        XCTAssertNotEqual(car.bots.map(\.guest.bot), ["mei"])
        car.guest.show(on: car.spy)
        try await waitUntil { car.bots.map(\.guest.bot) == ["mei"] }
    }

    /// A new voice screen the car refuses (Mute's) leaves the call on the one it had.
    @MainActor
    func testARefusedNewScreenKeepsTheCall() async throws {
        let car = try car()
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening && car.guest.isTemplatePresented }
        let had = car.guest.template
        car.spy.completesImmediately = false
        car.tap(.mute)
        try await waitUntil { car.spy.parkedInstallCount > 0 }
        car.spy.completeParkedInstall(success: false)
        try await waitUntil { car.guest.template === had }
        XCTAssertEqual(car.guest.surface, .voice)
        XCTAssertEqual(car.guest.call?.phase, .muted)
        XCTAssertTrue(car.spy.templates.last === had)
        // It still shows Mute, so a tap there keeps the call muted and asks for the right screen again.
        car.spy.completesImmediately = true
        car.tap(.mute)
        try await waitUntil { car.guest.isTemplatePresented && car.guest.template !== had }
        XCTAssertEqual(car.guest.call?.phase, .muted)
        XCTAssertEqual(car.captures.count, 1)
    }

    /// The car can send Mute again, or late, from a screen it's replacing: it never opens the microphone,
    /// whether the muted screen is on its way or up, and also while Siri has the sound. Listen still does.
    @MainActor
    func testMuteTappedAgainNeverOpensTheMicrophone() async throws {
        for siri in [false, true] {
            let car = try car()
            car.guest.show(on: car.spy)
            try car.pick()
            try await waitUntil { car.guest.shownState == .listening && car.guest.isTemplatePresented }
            let old = car.guest.handlers()
            let shown = car.guest.template
            car.spy.completesImmediately = false
            car.tap(.mute, of: old)
            try await waitUntil { car.spy.parkedInstallCount > 0 }
            XCTAssertEqual(car.live, 0)
            if siri { car.guest.audioInterrupted() }
            car.tap(.mute, of: old)
            car.tap(.mute, of: old)
            try await Task.sleep(for: .milliseconds(50))
            car.spy.completesImmediately = true
            car.spy.completeParkedInstall()
            try await waitUntil { car.guest.isTemplatePresented && car.guest.template !== shown }
            if siri { car.guest.audioGivenBack() }
            car.tap(.mute, of: old)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(car.guest.call?.phase, .muted)
            XCTAssertEqual(car.live, 0)
            XCTAssertEqual(car.captures.count, 1)

            car.tap(.resume)
            car.tap(.resume)
            try await waitUntil { car.guest.call?.phase == .listening && car.live == 1 }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(car.guest.call?.phase, .listening, "Listen tapped twice doesn't mute")
            XCTAssertEqual(car.captures.count, 2)
            car.guest.hide(endsDrive: true)
        }
    }

    /// Mute tapped just as Siri stopped the call, or as the words went off: the microphone stays closed after.
    @MainActor
    func testMuteHoldsForWhatTheCallDoesNext() async throws {
        let car = try car(respond: Self.host { _ in [] })
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        let old = car.guest.handlers()
        car.guest.audioInterrupted()
        car.tap(.mute, of: old)
        car.guest.audioGivenBack()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(car.captures.count, 1)
        XCTAssertEqual(car.live, 0)
        XCTAssertFalse(car.guest.isInCall)
        car.tap(.listen)
        try await waitUntil { car.guest.shownState == .listening && car.live == 1 }

        car.speak()
        try await waitUntil { car.guest.call?.phase == .waiting && car.guest.model?.runningTurn != nil }
        car.tap(.mute, of: old)
        let turn = try XCTUnwrap(car.mailbox.bodies("guest.classic").first?["turn"])
        let done = Self.says("Hello")(turn)
        try car.mailbox.deliver(kind: done[0].0, body: done[0].1, link: "dev_owner")
        // Until its screen is on the car there's no Listen to tap.
        try await waitUntil { car.guest.call?.phase == .muted && car.guest.isTemplatePresented && car.guest.templateControls?.isMicrophoneMuted == true }
        XCTAssertEqual(car.voice.spoken, ["Hello"], "the answer is still read")
        XCTAssertEqual(car.live, 0)
        XCTAssertTrue(car.captures.dropFirst(2).allSatisfy { $0.startCount == 0 }, "never opened")
        car.tap(.resume)
        try await waitUntil { car.guest.call?.phase == .listening && car.live == 1 }
    }

    /// The car refuses the screen with Mute after Listen. The muted screen it had closes the microphone again; when that
    /// is refused as well, the call ends.
    @MainActor
    func testNoMicrophoneStaysOpenWithoutItsScreen() async throws {
        for restores in [true, false] {
            let car = try car()
            car.guest.show(on: car.spy)
            try car.pick()
            try await waitUntil { car.guest.shownState == .listening && car.guest.isTemplatePresented }
            let open = car.guest.template
            car.tap(.mute)
            try await waitUntil { car.guest.isTemplatePresented && car.guest.template !== open }
            let muted = car.guest.template
            car.spy.completesImmediately = false
            car.tap(.resume)
            try await waitUntil { car.live == 1 && car.spy.parkedInstallCount == 1 }
            car.spy.completeParkedInstall(success: false)
            try await waitUntil { car.spy.parkedInstallCount == 1 }
            XCTAssertEqual(car.live, 0)
            XCTAssertTrue(car.guest.template === muted)
            car.spy.completeParkedInstall(success: restores)
            if restores {
                try await waitUntil { car.guest.isTemplatePresented }
                XCTAssertEqual(car.guest.call?.phase, .muted)
                car.tap(.end)
            }
            try await waitUntil { car.guest.surface == .list }
            XCTAssertNil(car.guest.call)
            XCTAssertEqual(car.live, 0)
            car.guest.hide(endsDrive: true)
        }
    }

    /// The screen on its way back after a refusal is taken off the car: the call ends, as with one that's up.
    @MainActor
    func testTheScreenComingBackTakenOffEndsTheCall() async throws {
        let car = try car()
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening && car.guest.isTemplatePresented }
        let had = try XCTUnwrap(car.guest.template)
        car.spy.completesImmediately = false
        car.tap(.mute)
        try await waitUntil { car.spy.parkedInstallCount == 1 }
        car.spy.completeParkedInstall(success: false)
        try await waitUntil { car.guest.template === had && !car.guest.isTemplatePresented && car.spy.parkedInstallCount == 1 }
        // Maps over it changes nothing.
        car.guest.templateDidDisappear(had)
        XCTAssertEqual(car.guest.surface, .voice)
        car.spy.simulateTemplateRemovedFromStack(had)
        car.guest.templateDidDisappear(had)
        XCTAssertEqual(car.guest.surface, .list)
        XCTAssertNil(car.guest.call)
        car.spy.completeParkedInstall(success: true)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(car.guest.surface, .list, "its late answer brings nothing back")
    }

    /// End before anything was said: there's no chat to go on in.
    @MainActor
    func testEndBeforeAnythingWasSaidOffersNoContinue() async throws {
        let car = try car()
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.guest.end()
        let items = car.guest.list?.sections.flatMap(\.items).compactMap { $0 as? CPListItem } ?? []
        XCTAssertFalse(items.isEmpty)
        XCTAssertFalse(items.contains { $0.detailText?.hasPrefix(AppLocalization.string("Continue")) == true })
    }

    /// A Listen from an earlier muted screen comes after a newer Mute, or while the old screen is still being put back:
    /// it opens nothing. A Mute tapped then doesn't cost the call either, and Listen works once a screen is there.
    @MainActor
    func testOnlyTheScreenOnTheCarOpensTheMicrophone() async throws {
        let car = try car()
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening && car.guest.isTemplatePresented }
        let first = car.guest.template
        car.tap(.mute)
        try await waitUntil { car.guest.isTemplatePresented && car.guest.template !== first }
        let old = car.guest.handlers()
        let muted = car.guest.template
        car.tap(.resume)
        try await waitUntil { car.live == 1 && car.guest.isTemplatePresented && car.guest.template !== muted }
        let shown = car.guest.template

        car.spy.completesImmediately = false
        car.tap(.mute)
        try await waitUntil { car.spy.parkedInstallCount == 1 }
        car.spy.completeParkedInstall(success: false)
        try await waitUntil { car.spy.parkedInstallCount == 1 && car.guest.template === shown }
        car.tap(.resume, of: old)
        car.tap(.listen, of: old)
        car.tap(.resume)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(car.live, 0)
        car.tap(.mute)
        try await waitUntil { car.spy.parkedInstallCount == 2 }
        car.spy.completeParkedInstall(success: false)
        try await waitUntil { car.spy.parkedInstallCount == 1 && car.guest.template === shown }
        XCTAssertEqual(car.guest.surface, .voice)
        car.spy.completesImmediately = true
        car.spy.completeParkedInstall()
        try await waitUntil { car.guest.isTemplatePresented }
        car.tap(.resume, of: old)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(car.guest.call?.phase, .muted)
        XCTAssertEqual(car.live, 0)
        XCTAssertEqual(car.captures.count, 2)

        car.tap(.mute)
        try await waitUntil { car.guest.isTemplatePresented && car.guest.template !== shown }
        car.tap(.resume)
        try await waitUntil { car.guest.call?.phase == .listening && car.live == 1 }
    }

    /// The old screen refused only after End and another pick: that pick's call goes on.
    @MainActor
    func testALateRefusalLeavesTheNextCallAlone() async throws {
        let car = try car()
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening && car.guest.isTemplatePresented }
        car.spy.completesImmediately = false
        car.tap(.mute)
        try await waitUntil { car.spy.parkedInstallCount == 1 }
        car.spy.completeParkedInstall(success: false)
        try await waitUntil { car.spy.parkedInstallCount == 1 }
        car.tap(.end)
        XCTAssertEqual(car.guest.surface, .list)
        car.spy.completesImmediately = true
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening && car.live == 1 }
        let call = car.guest.call
        car.spy.completeParkedInstall(success: false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(car.guest.call === call)
        XCTAssertEqual(car.guest.surface, .voice)
        XCTAssertEqual(car.live, 1)
    }

    /// The driver's own calls keep their one microphone button.
    @MainActor
    func testTheOwnersMicrophoneButtonStillToggles() {
        var toggles = 0
        let own = CarPlayVoiceActionHandlers(startListening: {}, toggleMicrophone: { toggles += 1 }, endConversation: {})
        for button in [CarPlayVoiceButton.mute, .unmute, .resume] { CarPlayVoiceTemplateFactory.tapped(button, handlers: own) }
        XCTAssertEqual(toggles, 3)
    }

    /// Stop is offered only once there's a turn to stop.
    func testStopWaitsForATurn() {
        var controls = CarPlayVoiceControls.initial
        controls.guest = CarPlayGuestTexts()
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .processing, controls: controls), [.end])
        controls.guest?.canStop = true
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .processing, controls: controls), [.stop, .end])
        XCTAssertEqual(CarPlayVoiceButton.buttons(for: .processing, controls: .initial), [.mute, .end])
    }

    /// Nobody can answer iOS's question on a phone put away: the car says what to do once parked.
    @MainActor
    func testACallNeedingPermissionWaitsUntilParked() async throws {
        let car = try car()
        car.allowed = false
        car.guest.show(on: car.spy)
        try car.pick()
        try await waitUntil { car.guest.shownState == .error }
        XCTAssertEqual(car.guest.call?.reason, "no_permission")
        XCTAssertTrue(car.captures.isEmpty)
        try await waitUntil { car.announced == [CarPlayGuestCoordinator.errorWords("no_permission")] }
        XCTAssertNotEqual(CarPlayGuestCoordinator.errorWords("no_permission"), GuestClassicCall.overText("no_permission"))
        XCTAssertEqual(CarPlayGuestCoordinator.errorWords("revoked"), GuestClassicCall.overText("revoked"))
    }

    /// Two owners' bots of one name are told apart, and the list keeps to CarPlay's limit.
    func testTheCarsRowsNameOwnersAndKeepToTheLimit() {
        let bots = (0..<14).map { SharedBotListing(guest: ShareDraftGuest(owner: "o\($0)", bot: "furina", share: "s"), ownerName: "Owner \($0)", botName: "Furina") }
        let rows = CarPlayGuestRow.rows(bots: bots, continuing: bots[3], hasOwnHome: true, limit: 12)
        XCTAssertEqual(rows.count, 12)
        XCTAssertEqual(rows.first, .goOn(bots[3]))
        XCTAssertEqual(rows.last, .ownHome)
        XCTAssertEqual(rows[1], .bot(bots[0]))
        XCTAssertNotEqual(rows[1], rows[2])
        XCTAssertEqual(CarPlayGuestRow.rows(bots: [], continuing: nil, hasOwnHome: false, limit: 12), [.nothing])
    }

    /// A device with only guest access opens on its shared bots; the owner's side is never connected.
    @MainActor
    func testTheCarOpensOnSharedBotsWithoutADashboard() async throws {
        let car = try car()
        let owner = CarPlayVoiceCoordinator()
        owner.autoEstablishOnConnect = false
        let state = AppState(defaults: makeScratchDefaults("GuestCarPlay"), loadSavedConnection: false)
        XCTAssertTrue(state.savedDashboardRegistry.dashboards.isEmpty)
        owner.appStateProvider = { state }
        let router = CarPlaySceneRouter(owner: owner, guest: car.guest, app: car.app, appState: { state })
        defer { router.disconnect() }
        router.connect(car.spy)
        XCTAssertEqual(router.route, .guestApp)
        XCTAssertTrue(router.isConnected)
        XCTAssertEqual(car.guest.surface, .list)
        XCTAssertFalse(owner.isConnected)
        XCTAssertEqual(car.spy.voiceRootCount, 0)
        XCTAssertNil(car.guest.showOwnHome)
        // A sign-in on the phone during the drive keeps the last guest chat for Continue.
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        car.guest.end()
        let chat = try XCTUnwrap(car.guest.model)
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://example.com")
        state.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home])
        try await waitUntil { router.route == .fullApp }
        XCTAssertEqual(car.guest.surface, .hidden)
        XCTAssertTrue(car.guest.model === chat)
        router.disconnect()
        XCTAssertEqual(car.guest.surface, .hidden)
        XCTAssertNil(car.guest.model)
    }

    /// Beside the driver's own Hermes, which the car opens on as before. The shared bots take the
    /// screen only when tapped, and give it up at once when the driver's own voice needs it.
    @MainActor
    func testSharedBotsBesideTheDriversOwnHermes() async throws {
        let car = try car()
        let own = CarPlayVoiceCoordinatorTests.makeSharedHarness()
        defer { own.defaults.removePersistentDomain(forName: own.defaultsSuiteName) }
        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "https://example.com")
        own.appState.savedDashboardRegistry = SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home])
        let owner = own.coordinator
        let router = CarPlaySceneRouter(owner: owner, guest: car.guest, app: car.app, appState: { own.appState })
        defer { router.disconnect() }
        router.connect(car.spy)
        XCTAssertEqual(router.route, .fullApp)
        XCTAssertEqual(car.guest.surface, .hidden)
        XCTAssertTrue(owner.isConnected)
        XCTAssertTrue(car.spy.templates.last is CPVoiceControlTemplate)
        try await waitUntil { owner.isTemplatePresented }

        // Not from the voice screen, only from the tabs.
        owner.makeBrowseHandlers().openSharedBots()
        XCTAssertEqual(car.guest.surface, .hidden)
        owner.showHome()
        owner.makeBrowseHandlers().openSharedBots()
        XCTAssertEqual(car.guest.surface, .list)

        // Back to the tabs.
        car.guest.tapped(.ownHome)
        XCTAssertEqual(car.guest.surface, .hidden)
        XCTAssertTrue(car.spy.templates.last === owner.home?.tabBar)

        // A voice of the driver's own left open at Ready or Error doesn't block the row or the call.
        own.openVoice(session: "own")
        XCTAssertTrue(own.appState.isCallHoldingAudio)
        owner.makeBrowseHandlers().openSharedBots()
        XCTAssertFalse(own.appState.isCallHoldingAudio)
        XCTAssertEqual(car.guest.surface, .list)
        car.guest.tapped(.ownHome)

        // The driver's own call starts on the phone: the guest's ends first.
        owner.makeBrowseHandlers().openSharedBots()
        try car.pick()
        try await waitUntil { car.guest.shownState == .listening }
        owner.conversationStartingOnPhone(in: own.appState)
        XCTAssertEqual(car.guest.surface, .hidden)
        XCTAssertNil(car.guest.call)
        XCTAssertTrue(car.spy.templates.last === owner.template)
        XCTAssertFalse(owner.isBrowsing)
    }
}
