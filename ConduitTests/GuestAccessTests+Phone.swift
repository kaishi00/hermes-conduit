//
//  GuestAccessTests+Phone.swift
//  ConduitTests
//
//  Guest access stage 6: what a shared bot may read on this device
//  (GuestPhoneDesk), over the real sealed lane, a fake owner's mailbox and
//  made-up phone data.
//

import CoreLocation
import SwiftUI
import XCTest
@testable import Conduit

@MainActor
private final class FakePhone: GuestPhoneReading {
    var allowed: Set<GuestPhoneKind> = Set(GuestPhoneKind.allCases)
    var grants = true
    var reads: [GuestPhoneAsk] = []
    /// What happens while a read is going on.
    var meanwhile: () -> Void = {}
    static let word = "Zebrafinch"

    func isAllowed(_ kind: GuestPhoneKind) -> Bool { allowed.contains(kind) }
    func requestAccess(_ kind: GuestPhoneKind) async -> Bool {
        if grants { allowed.insert(kind) }
        return grants
    }
    func read(_ ask: GuestPhoneAsk) async -> GuestJSON? {
        reads.append(ask)
        meanwhile()
        // What it started (Leave) gets going, as during a real read.
        try? await Task.sleep(nanoseconds: 50_000_000)
        return .obj(["events": .array([.obj(["title": .string(Self.word)])]), "more": .bool(false)])
    }
}

extension GuestAccessTests {
    private static let phoneMarker = String(repeating: "a", count: 64)
    private static let phoneTurn = "t_phone_0001"

    @MainActor
    private final class PhoneRig {
        let session: GuestSession
        let mailbox: GuestFakeOwnerMailbox
        let clock: GuestTestClock
        let desk: GuestPhoneDesk
        let reader: FakePhone
        let defaults: UserDefaults
        var place = GuestPhonePlace.front

        init(session: GuestSession, mailbox: GuestFakeOwnerMailbox, clock: GuestTestClock, defaults: UserDefaults) {
            self.session = session
            self.mailbox = mailbox
            self.clock = clock
            self.defaults = defaults
            let phone = FakePhone()
            reader = phone
            var here: @MainActor () -> GuestPhonePlace = { .front }
            desk = GuestPhoneDesk(reader: phone, defaults: defaults, now: { clock.now }, place: { here() })
            here = { [unowned self] in self.place }
            desk.attach(session)
        }

        var answers: [GuestJSON] { mailbox.bodies("guest.phone.answer") }
        var codes: [String?] { answers.map { $0["code"]?.string } }
    }

    /// A device whose Furina is shared, with a message of its own under way.
    @MainActor
    private func phone(on kinds: [GuestPhoneKind] = GuestPhoneKind.allCases, always: Bool = false,
                       features: [String] = ["phone"], open: Bool = true, stopped: Bool? = nil,
                       defaults: UserDefaults? = nil) throws -> PhoneRig {
        var access = try Self.access()
        access.featureList = features
        access.botShares = ["furina": "share-1"]
        if !kinds.isEmpty {
            access.phoneChoices = ["furina": GuestPhoneChoices(grant: Self.phoneMarker, share: "share-1", kinds: kinds, alwaysLocation: always)]
        }
        let turns = open ? [GuestOpenTurn(turn: Self.phoneTurn, chat: "c_1", bot: "furina", text: "What's on today?", lastContiguous: -1,
                                          sentAt: Date(timeIntervalSince1970: 1_797_600_000), retryOf: nil, share: "share-1", stopped: stopped)] : []
        let marker = Self.phoneMarker
        let (session, mailbox, _, clock) = try sessionFixture(respond: { opened in
            switch opened.kind {
            case "guest.phone.answer": return Self.ok(opened, .obj([:]))
            case "guest.bots":
                return Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]),
                                             "features": .array([.string("phone")]), "classic": .string(marker)]))
            case "guest.send": return Self.ok(opened, .obj(["turn": opened.body["turn"] ?? .null, "chat": .string("c_1")]))
            default: return []
            }
        }, openTurns: turns, access: access)
        session.start()
        addTeardownBlock { @MainActor in session.stop() }
        return PhoneRig(session: session, mailbox: mailbox, clock: clock, defaults: defaults ?? makeScratchDefaults("GuestPhone"))
    }

    @MainActor
    private func ask(_ rig: PhoneRig, id: String = "ask-1", kind: GuestPhoneKind = .calendar, audience: String = "private",
                     grant: String? = nil, turn: String? = nil, bot: String = "furina", chat: String = "c_1", ends: TimeInterval = 60,
                     from: String? = "2026-12-27", to: String? = "2026-12-27") throws {
        var body: [String: GuestJSON] = [
            "ask": .string(id), "turn": .string(turn ?? Self.phoneTurn), "chat": .string(chat), "bot": .string(bot),
            "grant": .string(grant ?? Self.phoneMarker), "kind": .string(kind.rawValue),
            "audience": .string(audience), "until": .int(Int(rig.clock.now.addingTimeInterval(ends).timeIntervalSince1970))]
        body["from"] = from.map(GuestJSON.string)
        body["to"] = to.map(GuestJSON.string)
        let ask = try XCTUnwrap(GuestPhoneAsk(json: .object(body.map { GuestJSON.Member($0.key, $0.value) })))
        rig.session.onPhoneAsk?(ask)
    }

    @MainActor
    private func settle() async { try? await Task.sleep(nanoseconds: 400_000_000) }

    /// A switched-on calendar in a Private chat answers by itself, once however often the ask comes.
    @MainActor
    func testAPrivateChatsCalendarAskIsAnsweredOnce() async throws {
        let rig = try phone()
        try ask(rig)
        try ask(rig)
        try await waitUntil { rig.answers.count == 1 }
        await settle()
        XCTAssertEqual(rig.answers.count, 1)
        XCTAssertEqual(rig.answers.first?["ask"]?.string, "ask-1")
        XCTAssertEqual(rig.answers.first?["ok"]?.bool, true)
        XCTAssertEqual(rig.reader.reads.count, 1)
        XCTAssertNil(rig.desk.question)
    }

    /// Everything that isn't this device's own open message, under this very grant, reads nothing.
    @MainActor
    func testAnAskThatIsntForThisMessageReadsNothing() async throws {
        let rig = try phone()
        try ask(rig, id: "other-turn", turn: "t_other_00001")
        try ask(rig, id: "other-bot", bot: "kumo")
        try ask(rig, id: "other-chat", chat: "c_2")
        try ask(rig, id: "late", ends: -1)
        await settle()
        XCTAssertEqual(rig.answers.count, 0)
        XCTAssertEqual(rig.reader.reads.count, 0)
    }

    /// Days it can't read are never put to the guest, even in a chat that asks first.
    @MainActor
    func testAnAskWithDaysItCantReadIsRefused() async throws {
        let rig = try phone()
        try ask(rig, id: "ask-1", audience: "shared", from: "tomorrow")
        try ask(rig, id: "ask-2", audience: "shared", from: nil, to: nil)
        try ask(rig, id: "ask-3", kind: .reminders, audience: "shared", from: nil, to: "soon")
        try await waitUntil { rig.answers.count == 3 }
        XCTAssertEqual(rig.codes, ["failed", "failed", "failed"])
        XCTAssertNil(rig.desk.question)
        XCTAssertEqual(rig.reader.reads.count, 0)
    }

    @MainActor
    func testNothingIsOnUntilTheGuestTurnsItOn() async throws {
        let rig = try phone(on: [])
        for kind in GuestPhoneKind.allCases { XCTAssertFalse(rig.desk.isOn(kind, bot: "furina", in: rig.session)) }
        XCTAssertEqual(rig.session.phoneOffers?("furina"), [])
        try ask(rig)
        try await waitUntil { rig.answers.count == 1 }
        XCTAssertEqual(rig.codes, ["off"])
        XCTAssertEqual(rig.reader.reads.count, 0)
    }

    @MainActor
    func testTurningOnAsksIOSAndBindsToTheGrant() async throws {
        let rig = try phone(on: [])
        rig.reader.allowed = []
        rig.reader.grants = false
        let refused = await rig.desk.turnOn(.calendar, bot: "furina", in: rig.session)
        XCTAssertEqual(refused, .notAllowed)
        XCTAssertNil(rig.session.access.phoneChoices)
        rig.reader.grants = true
        let failed = await rig.desk.turnOn(.calendar, bot: "furina", in: rig.session)
        XCTAssertNil(failed)
        XCTAssertEqual(rig.session.access.phoneChoices?["furina"], GuestPhoneChoices(grant: Self.phoneMarker, share: "share-1", kinds: [.calendar]))
        XCTAssertEqual(rig.session.phoneOffers?("furina"), [.calendar])
    }

    /// Always allow turned off while the location is being found: nobody was asked, so nothing goes.
    @MainActor
    func testTurningAlwaysAllowOffStopsALocationOnItsWay() async throws {
        let rig = try phone(always: true)
        rig.reader.meanwhile = { rig.desk.setAlwaysLocation(false, bot: "furina", in: rig.session) }
        try ask(rig, kind: .location)
        try await waitUntil { rig.answers.count == 1 }
        XCTAssertEqual(rig.reader.reads.count, 1)
        XCTAssertEqual(rig.codes, ["denied"])
        XCTAssertNil(rig.answers.first?["data"])
        // The next one asks, and that OK is enough by itself.
        rig.reader.meanwhile = {}
        try ask(rig, id: "ask-2", kind: .location)
        try await waitUntil { rig.desk.question?.id == "ask-2" }
        rig.desk.choose(.once, for: "ask-2")
        try await waitUntil { rig.answers.count == 2 }
        XCTAssertEqual(rig.answers.last?["ok"]?.bool, true)
    }

    /// Off counts though the Keychain won't take it, through a later grant that can't be dropped either,
    /// and after a relaunch that reads the older record back.
    @MainActor
    func testAnOffTheKeychainRefusedStaysOff() async throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        let rig = try phone()
        backend.failingAccounts = [KeychainHelper.guestAccessKey]
        rig.desk.turnOff(.calendar, bot: "furina", in: rig.session)
        XCTAssertEqual(rig.session.access.phoneChoices?["furina"]?.kinds.contains(.calendar), true, "The save failed")
        XCTAssertFalse(rig.desk.isOn(.calendar, bot: "furina", in: rig.session))
        XCTAssertTrue(rig.desk.isOn(.reminders, bot: "furina", in: rig.session))

        let marker = Self.phoneMarker
        rig.mailbox.respond = { opened in
            switch opened.kind {
            case "guest.bots": return Self.ok(opened, .obj([
                "bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]), "features": .array([.string("phone")]),
                "classic": .string(String(repeating: "b", count: 64))]))
            default: return Self.ok(opened, .obj([:]))
            }
        }
        await rig.desk.recheck(rig.session)
        for kind in GuestPhoneKind.allCases { XCTAssertFalse(rig.desk.isOn(kind, bot: "furina", in: rig.session)) }
        try ask(rig)
        try await waitUntil { rig.answers.count == 1 }
        XCTAssertEqual(rig.codes, ["off"])

        let relaunched = GuestPhoneDesk(reader: rig.reader, defaults: rig.defaults, place: { .front })
        XCTAssertFalse(relaunched.isOn(.calendar, bot: "furina", in: rig.session))
        XCTAssertEqual(rig.reader.reads.count, 0)
        // Chosen again, and saved: on, and only that.
        backend.failingAccounts = []
        rig.mailbox.respond = { opened in
            Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]),
                                  "features": .array([.string("phone")]), "classic": .string(marker)]))
        }
        let failed = await relaunched.turnOn(.reminders, bot: "furina", in: rig.session)
        XCTAssertNil(failed)
        XCTAssertEqual(rig.session.access.phoneChoices?["furina"]?.kinds, [.reminders])
        XCTAssertTrue(relaunched.isOn(.reminders, bot: "furina", in: rig.session))
    }

    /// Stop is kept with the turn, so a relaunch before the owner heard it reads nothing.
    @MainActor
    func testStopHoldsOverARelaunch() async throws {
        let rig = try phone()
        try? await rig.session.stopTurn(Self.phoneTurn)
        XCTAssertEqual(rig.session.access.openTurns.first?.stopped, true)
        let relaunched = try phone(stopped: true)
        try ask(relaunched)
        await settle()
        XCTAssertEqual(relaunched.answers.count, 0)
        XCTAssertEqual(relaunched.reader.reads.count, 0)
    }

    /// Neither saved nor heard: the Keychain refused the Stop, the owner never answered it, and the app was
    /// opened again on the record from before it. The stopped message still reads nothing; a new one does.
    @MainActor
    func testAStopThatWasNeitherSavedNorHeardHoldsOverARelaunch() async throws {
        let backend = InMemoryKeychainBackend()
        KeychainHelper.useBackendForTesting(backend)
        let rig = try phone()
        rig.mailbox.respond = { _ in [] }
        backend.failingAccounts = [KeychainHelper.guestAccessKey]
        do {
            try await rig.session.stopTurn(Self.phoneTurn)
            XCTFail("The owner never answered")
        } catch {}
        let kept = try XCTUnwrap(rig.session.access.openTurns.first)
        XCTAssertEqual(kept.turn, Self.phoneTurn)
        XCTAssertNil(kept.stopped, "The save failed")
        rig.session.stop()

        backend.failingAccounts = []
        let relaunched = try phone(defaults: rig.defaults)
        XCTAssertEqual(relaunched.session.access.openTurns.first?.turn, Self.phoneTurn)
        XCTAssertNil(relaunched.session.access.openTurns.first?.stopped)
        XCTAssertTrue(relaunched.session.stoppedTurns.isEmpty)
        try ask(relaunched)
        await settle()
        XCTAssertEqual(relaunched.answers.count, 0)
        XCTAssertEqual(relaunched.reader.reads.count, 0)

        let sent = try await relaunched.session.send(chat: "c_1", bot: "furina", text: "And now?")
        try ask(relaunched, id: "ask-2", turn: sent.turn)
        try await waitUntil { relaunched.answers.count == 1 }
        XCTAssertEqual(relaunched.answers.first?["ask"]?.string, "ask-2")
        XCTAssertEqual(relaunched.answers.first?["ok"]?.bool, true)
        XCTAssertEqual(relaunched.reader.reads.map(\.turn), [sent.turn])
    }

    /// An ask from before the bot was shared again is refused, and what was chosen since stays.
    @MainActor
    func testAnOlderGrantsAskLeavesNewerChoices() async throws {
        let rig = try phone()
        try ask(rig, grant: String(repeating: "0", count: 64))
        try await waitUntil { rig.answers.count == 1 }
        await settle()
        XCTAssertEqual(rig.codes, ["off"])
        XCTAssertTrue(rig.desk.isOn(.calendar, bot: "furina", in: rig.session))
    }

    /// A lock comes before what's on screen: CarPlay can run the app with the phone locked, or on another app.
    func testALockComesBeforeWhatIsOnScreen() {
        XCTAssertEqual(GuestPhonePlace.of(waits: false, unlocked: true, onPhone: true), .front)
        XCTAssertEqual(GuestPhonePlace.of(waits: false, unlocked: true, onPhone: false), .behind)
        XCTAssertEqual(GuestPhonePlace.of(waits: false, unlocked: false, onPhone: true), .locked)
        XCTAssertEqual(GuestPhonePlace.of(waits: true, unlocked: true, onPhone: true), .locked)
    }

    func testTheSheetSaysTheYear() throws {
        let ask = try XCTUnwrap(GuestPhoneAsk(json: .obj([
            "ask": .string("a"), "turn": .string("t"), "chat": .string("c"), "bot": .string("furina"), "grant": .string("g"),
            "kind": .string("calendar"), "from": .string("2026-12-27"), "to": .string("2037-12-27"), "audience": .string("private"), "until": .int(1)])))
        XCTAssertTrue(GuestPhoneWords.what(ask).contains("2026"))
        XCTAssertTrue(GuestPhoneWords.what(ask).contains("2037"))
    }

    /// Shared again since: the ask is refused, and once the owner confirms its new marker every switch is off.
    @MainActor
    func testAnotherGrantOfTheBotTurnsTheSwitchesOff() async throws {
        let rig = try phone()
        rig.mailbox.respond = { opened in
            opened.kind == "guest.bots" ? Self.ok(opened, .obj([
                "bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]), "features": .array([.string("phone")]),
                "classic": .string(String(repeating: "b", count: 64))])) : Self.ok(opened, .obj([:]))
        }
        try ask(rig, grant: String(repeating: "b", count: 64))
        try await waitUntil { rig.answers.count == 1 }
        XCTAssertEqual(rig.codes, ["off"])
        try await waitUntil { !rig.desk.isOn(.calendar, bot: "furina", in: rig.session) }
        XCTAssertEqual(rig.reader.reads.count, 0)
    }

    @MainActor
    func testLocationIsAskedForEachTimeUnlessAlwaysAllowed() async throws {
        let rig = try phone()
        for id in ["ask-1", "ask-2"] {
            try ask(rig, id: id, kind: .location)
            try await waitUntil { rig.desk.question?.id == id }
            XCTAssertEqual(rig.desk.question?.offersChat, false)
            XCTAssertEqual(rig.reader.reads.count, id == "ask-1" ? 0 : 1)
            rig.desk.choose(.once, for: id)
            try await waitUntil { rig.answers.count == (id == "ask-1" ? 1 : 2) }
        }
        rig.desk.setAlwaysLocation(true, bot: "furina", in: rig.session)
        try ask(rig, id: "ask-3", kind: .location)
        try await waitUntil { rig.answers.count == 3 }
        XCTAssertEqual(rig.reader.reads.count, 3)
    }

    /// In a chat others can see every kind asks first, and says so, Always allow or not.
    @MainActor
    func testAChatOthersCanSeeAsksFirst() async throws {
        let rig = try phone(always: true)
        try ask(rig, kind: .location, audience: "shared")
        try await waitUntil { rig.desk.question != nil }
        let question = try XCTUnwrap(rig.desk.question)
        XCTAssertTrue(question.offersChat)
        XCTAssertTrue(GuestPhoneWords.audience(question).contains("Eric"))
        XCTAssertEqual(rig.reader.reads.count, 0)
        rig.desk.choose(.chat, for: question.id)
        try await waitUntil { rig.answers.count == 1 }
        // Allowed for this chat and this kind only.
        try ask(rig, id: "ask-2", kind: .location, audience: "shared")
        try await waitUntil { rig.answers.count == 2 }
        try ask(rig, id: "ask-3", kind: .calendar, audience: "anything else")
        try await waitUntil { rig.desk.question?.id == "ask-3" }
        XCTAssertEqual(rig.reader.reads.count, 2)
    }

    @MainActor
    func testANoStandsForTheRestOfTheMessage() async throws {
        let rig = try phone()
        try ask(rig, audience: "shared")
        try await waitUntil { rig.desk.question != nil }
        rig.desk.choose(.deny, for: "ask-1")
        try await waitUntil { rig.answers.count == 1 }
        try ask(rig, id: "ask-2", audience: "shared")
        try await waitUntil { rig.answers.count == 2 }
        XCTAssertEqual(rig.codes, ["denied", "denied"])
        XCTAssertEqual(rig.reader.reads.count, 0)
        XCTAssertNil(rig.desk.question)
    }

    /// The sheet goes when Conduit leaves the screen. Back a moment later, nothing was allowed.
    @MainActor
    func testAnAskThatWentAwayUnansweredIsNeverAYes() async throws {
        let rig = try phone()
        try ask(rig, kind: .location)
        try await waitUntil { rig.desk.question != nil }
        rig.place = .behind
        try await waitUntil { rig.desk.question == nil }
        rig.place = .front
        try await waitUntil { rig.answers.count == 1 }
        XCTAssertEqual(rig.codes, ["open_app"])
        XCTAssertEqual(rig.reader.reads.count, 0)
    }

    /// Whatever ends the guest's OK while the phone is being read, what was read stays here.
    @MainActor
    func testWhatChangesDuringAReadStopsItsAnswer() async throws {
        let changes: [(String, String?, @MainActor (PhoneRig) -> Void)] = [
            ("switched off", "off", { $0.desk.turnOff(.calendar, bot: "furina", in: $0.session) }),
            ("paused", "off", { $0.desk.paused = true }),
            ("iOS permission", "not_allowed", { $0.reader.allowed = [] }),
            ("locked", "open_app", { $0.place = .locked }),
            ("revoked", nil, { $0.session.handle(Self.revokes($0)) }),
            ("time up", nil, { $0.clock.advance(120) }),
            ("no longer offered", nil, { rig in _ = rig.session.update { $0.featureList = [] } }),
            ("leaving", nil, { rig in Task { _ = await rig.session.leave() } }),
        ]
        for (name, code, change) in changes {
            let rig = try phone()
            rig.reader.meanwhile = { change(rig) }
            try ask(rig)
            try await waitUntil { rig.reader.reads.count == 1 }
            await settle()
            XCTAssertEqual(rig.codes, code.map { [$0] } ?? [], name)
            XCTAssertFalse(rig.answers.contains { $0["data"] != nil }, name)
        }
    }

    @MainActor
    private static func revokes(_ rig: PhoneRig) -> GuestDelivered {
        try! rig.mailbox.sealedForGuest(kind: "guest.revoked", body: .obj([:]), link: "dev_owner", seq: 99)
    }

    /// Stop counts here at once, before the owner has heard it.
    @MainActor
    func testStopEndsAnAskAtOnce() async throws {
        let rig = try phone()
        try ask(rig, kind: .location)
        try await waitUntil { rig.desk.question != nil }
        Task { try? await rig.session.stopTurn(Self.phoneTurn) }
        try await waitUntil { rig.desk.question == nil }
        await settle()
        XCTAssertEqual(rig.answers.count, 0)
        XCTAssertEqual(rig.reader.reads.count, 0)
    }

    /// Behind Siri on an unlocked phone a Private chat's calendar still answers; what needs an OK doesn't.
    @MainActor
    func testBehindAnotherAppOnlyWhatNeedsNoOKIsRead() async throws {
        let rig = try phone(always: true)
        rig.place = .behind
        try ask(rig, id: "calendar")
        try ask(rig, id: "shared", audience: "shared")
        try ask(rig, id: "location", kind: .location)
        try await waitUntil { rig.answers.count == 3 }
        rig.place = .locked
        try ask(rig, id: "locked")
        try await waitUntil { rig.answers.count == 4 }
        XCTAssertEqual(rig.codes, [nil, "open_app", "open_app", "open_app"])
        XCTAssertEqual(rig.reader.reads.map(\.id), ["calendar"])
    }

    /// Allowed for the whole chat, one others can see still waits for Conduit in front.
    @MainActor
    func testBehindAnotherAppAChatOthersCanSeeWaits() async throws {
        let rig = try phone()
        try ask(rig, audience: "shared")
        try await waitUntil { rig.desk.question != nil }
        rig.desk.choose(.chat, for: "ask-1")
        try await waitUntil { rig.answers.count == 1 }
        rig.place = .behind
        try ask(rig, id: "ask-2", audience: "shared")
        try await waitUntil { rig.answers.count == 2 }
        XCTAssertEqual(rig.codes, [nil, "open_app"])
        XCTAssertEqual(rig.reader.reads.count, 1)
    }

    /// Opening What bots can see turns off what was chosen under an older grant.
    @MainActor
    func testOpeningTheSwitchesChecksTheGrant() async throws {
        let rig = try phone(open: false)
        await rig.desk.recheck(rig.session)
        XCTAssertTrue(rig.desk.isOn(.calendar, bot: "furina", in: rig.session))
        rig.mailbox.respond = { opened in
            opened.kind == "guest.bots" ? Self.ok(opened, .obj([
                "bots": .array([.obj(["id": .string("furina"), "name": .string("Furina")])]), "features": .array([.string("phone")]),
                "classic": .string(String(repeating: "b", count: 64))])) : []
        }
        await rig.desk.recheck(rig.session)
        XCTAssertFalse(rig.desk.isOn(.calendar, bot: "furina", in: rig.session))
        XCTAssertNil(rig.session.access.phoneChoices?["furina"])
    }

    /// A message says what's on; an owner's plugin without this gets nothing more than before.
    @MainActor
    func testAMessageSaysWhatThisDeviceShares() async throws {
        let rig = try phone(on: [.location, .calendar], open: false)
        _ = try await rig.session.send(chat: "c_1", bot: "furina", text: "Hi")
        XCTAssertEqual(rig.mailbox.bodies("guest.send").last?["phone"], .array([.string("calendar"), .string("location")]))
        rig.desk.paused = true
        _ = try await rig.session.send(chat: "c_1", bot: "furina", text: "Hi")
        XCTAssertEqual(rig.mailbox.bodies("guest.send").last?["phone"], .array([]))
        let old = try phone(features: ["files"], open: false)
        _ = try await old.session.send(chat: "c_1", bot: "furina", text: "Hi")
        XCTAssertNil(old.mailbox.bodies("guest.send").last?["phone"])
    }

    /// The owner takes the bot back and shares it again: the switches start off.
    @MainActor
    func testABotTakenBackLosesItsSwitches() async throws {
        let rig = try phone(open: false)
        rig.mailbox.respond = { opened in
            opened.kind == "guest.bots" ? Self.ok(opened, .obj(["bots": .array([]), "features": .array([.string("phone")])])) : []
        }
        await rig.session.refreshBots()
        XCTAssertNil(rig.session.access.phoneChoices)
        XCTAssertEqual(rig.session.phoneOffers?("furina"), [])
    }

    func testDaysAndPlacesOnTheWire() throws {
        XCTAssertNil(GuestPhoneDays.start("2026-02-31"))
        XCTAssertNil(GuestPhoneDays.start("tomorrow"))
        let day = try XCTUnwrap(GuestPhoneDays.start("2026-12-27"))
        XCTAssertEqual(GuestPhoneDays.text(day, time: true), "2026-12-27T00:00")
        XCTAssertEqual(GuestPhoneDays.after(day).map { GuestPhoneDays.text($0, time: false) }, "2026-12-28")
        XCTAssertEqual(GuestPhoneDays.text(DateComponents(year: 2026, month: 1, day: 5), time: false), "2026-01-05")
        let fix = CLLocation(coordinate: .init(latitude: 40.712776, longitude: -74.005974), altitude: 0, horizontalAccuracy: 5,
                             verticalAccuracy: 0, timestamp: Date(timeIntervalSince1970: 1_798_387_200))
        XCTAssertEqual(GuestPhoneReader.json(fix)["location"], .obj(["lat": .double(40.713), "lon": .double(-74.006), "accuracy_m": .int(100), "at": .int(1_798_387_200)]))
        XCTAssertEqual(GuestPhoneReader.words(String(repeating: "é", count: 300)).unicodeScalars.count, 200)
    }
}

// MARK: - With a tapped notification

/// The consent sheet and a tapped notification's chat (GuestTapHost) on one root, as RootView has them.
extension GuestAccessTests {
    private struct AskRoot: View {
        let appState: AppState
        let app: GuestApp
        var body: some View {
            Color.clear
                .modifier(GuestTapHost(appState: appState, guestApp: app, isPrimaryWindow: true, rootIsHome: false))
                .modifier(GuestPhoneAskHost(appState: appState, desk: app.phone, isPrimaryWindow: true))
        }
    }

    @MainActor
    private struct AskScreen {
        let app: GuestApp
        let mailbox: GuestFakeOwnerMailbox
        let reader: FakePhone
        let session: GuestSession
        let window: UIWindow
        var answers: [GuestJSON] { mailbox.bodies("guest.phone.answer") }

        /// How many sheets are up, one over the other.
        var sheets: Int {
            var count = 0, top = window.rootViewController?.presentedViewController
            while let shown = top, !shown.isBeingDismissed { count += 1; top = shown.presentedViewController }
            return count
        }

        func ask(_ id: String) throws {
            session.onPhoneAsk?(try XCTUnwrap(GuestPhoneAsk(json: .obj([
                "ask": .string(id), "turn": .string("t_phone_0001"), "chat": .string("c_1"), "bot": .string("furina"),
                "grant": .string(String(repeating: "a", count: 64)), "kind": .string("calendar"), "from": .string("2026-12-27"),
                "to": .string("2026-12-27"), "audience": .string("shared"),
                "until": .int(Int(Date().timeIntervalSince1970) + 600)]))))
        }

        /// As iOS hands a tapped notification over: another chat of the same bot.
        func tap() {
            app.openTapped(first: .guest(GuestRoute(owner: session.access.ownerInbox, bot: "furina", chat: "c_2")), read: { .other }, other: {})
        }
    }

    @MainActor
    private func askScreen() throws -> AskScreen {
        KeychainHelper.useBackendForTesting(InMemoryKeychainBackend())
        var access = try Self.access()
        access.featureList = ["phone"]
        access.botShares = ["furina": "share-1"]
        access.phoneChoices = ["furina": GuestPhoneChoices(grant: String(repeating: "a", count: 64), share: "share-1", kinds: [.calendar])]
        access.openTurns = [GuestOpenTurn(turn: "t_phone_0001", chat: "c_1", bot: "furina", text: "What's on today?", lastContiguous: -1,
                                          sentAt: Date(), retryOf: nil, share: "share-1")]
        let store = GuestAccessStore()
        XCTAssertTrue(store.save(access))
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: .real(), guest: access.keys)
        mailbox.respond = { $0.kind == "guest.phone.answer" ? Self.ok($0, .obj([:])) : [] }
        let reader = FakePhone(), root = Self.tempRoot()
        let app = GuestApp(store: store, mailbox: { _ in mailbox }, downloadsRoot: root.appendingPathComponent("downloads"),
                           uploadsRoot: root.appendingPathComponent("uploads"),
                           phone: GuestPhoneDesk(reader: reader, defaults: makeScratchDefaults("GuestPhoneTap"), place: { .front }))
        app.refresh()
        let session = try XCTUnwrap(app.session(ownerInbox: access.ownerInbox))

        let home = SavedDashboard(id: UUID(), label: "Home", normalizedURL: "http://127.0.0.1:1")
        let defaults = makeScratchDefaults("GuestPhoneTapApp")
        let state = AppState(defaults: defaults, loadSavedConnection: false,
                             dashboardRegistry: SavedDashboardRegistry(activeDashboardID: home.id, dashboards: [home]),
                             clearSessionPresentationCache: {}, reconnectScheduler: { _, _ in {} },
                             sessionPresentationCache: SessionPresentationCache(defaults: defaults))
        state.showLogin = false
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: AskRoot(appState: state, app: app).environmentObject(state))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            app.standDownTap()
            for session in app.sessions.values { session.stop() }
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        return AskScreen(app: app, mailbox: mailbox, reader: reader, session: session, window: window)
    }

    /// A notification tapped over the question opens its chat and answers nothing. The question is still
    /// there under it, and the later OK goes to the ask it was put for.
    @MainActor
    func testATappedNotificationNeverAnswersAnAsk() async throws {
        let screen = try askScreen()
        try screen.ask("ask-1")
        try await waitUntil(timeout: 20) { screen.sheets == 1 }
        screen.tap()
        try await waitUntil(timeout: 20) { screen.sheets == 2 && screen.app.tapScreenChat?.chat == "c_2" }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(screen.app.phone.question?.id, "ask-1")
        XCTAssertEqual(screen.answers.count, 0)
        XCTAssertEqual(screen.reader.reads.count, 0)

        screen.app.closeTapScreen()
        try await waitUntil(timeout: 20) { screen.sheets == 1 }
        XCTAssertEqual(screen.app.phone.question?.id, "ask-1")
        XCTAssertEqual(screen.answers.count, 0)
        screen.app.phone.choose(.once, for: "ask-1")
        try await waitUntil(timeout: 20) { screen.answers.count == 1 }
        XCTAssertEqual(screen.answers.first?["ask"]?.string, "ask-1")
        XCTAssertEqual(screen.answers.first?["ok"]?.bool, true)
        XCTAssertEqual(screen.reader.reads.map(\.chat), ["c_1"])
    }

    /// A question over a tapped chat leaves that chat where it is. Closing the chat under it answers
    /// nothing: the question comes back, and its no goes to the ask it was put for.
    @MainActor
    func testAnAskOverATappedChatLeavesItOpen() async throws {
        let screen = try askScreen()
        screen.tap()
        try await waitUntil(timeout: 20) { screen.sheets == 1 && screen.app.tapScreenChat?.chat == "c_2" }
        let tapped = screen.app.tapScreen
        try screen.ask("ask-2")
        try await waitUntil(timeout: 20) { screen.sheets == 2 }
        XCTAssertEqual(screen.app.phone.question?.id, "ask-2")
        XCTAssertEqual(screen.app.tapScreen, tapped)
        XCTAssertEqual(screen.app.tapScreenChat?.chat, "c_2")

        screen.app.closeTapScreen()
        try await waitUntil(timeout: 20) { screen.app.tapScreen == nil && screen.sheets == 1 }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(screen.app.phone.question?.id, "ask-2")
        XCTAssertEqual(screen.answers.count, 0)
        screen.app.phone.choose(.deny, for: "ask-2")
        try await waitUntil(timeout: 20) { screen.answers.count == 1 && screen.sheets == 0 }
        XCTAssertEqual(screen.answers.first?["ask"]?.string, "ask-2")
        XCTAssertEqual(screen.answers.first?["code"]?.string, "denied")
        XCTAssertEqual(screen.reader.reads.count, 0)
        XCTAssertNil(screen.app.openRoute)
    }

    /// Both hosts, and the share one, sit on the app's root once each.
    func testTheRootHostsAsksTapsAndSharesOnce() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Conduit/Views/RootView.swift"), encoding: .utf8)
        for host in ["GuestPhoneAskHost(", "GuestTapHost(", "GuestShareHost("] {
            XCTAssertEqual(source.components(separatedBy: ".modifier(" + host).count, 2, host)
        }
    }
}
