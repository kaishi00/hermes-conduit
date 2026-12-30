//  GuestAccessTests+ReminderCalls.swift
//  ConduitTests
//
//  Guest access stage 5: a reminder that calls. One ring, spoken only on the owner's ok, on one device.

import Foundation
import SwiftUI
import UserNotifications
import XCTest
@testable import Conduit

@MainActor
private final class RingSound: GuestRingSounding {
    private(set) var on = false
    private(set) var starts = 0
    func start() { on = true; starts += 1 }
    func stop() { on = false }
}

/// A voice that says when it was asked to, and finishes when told.
@MainActor
private final class RingVoice: OnDeviceSpeechSynthesizing {
    private(set) var spoken: [String] = []
    private(set) var stops = 0
    var holds = false
    private var done: (@MainActor () -> Void)?
    var gaveUp = false

    func speak(_ text: String, language: String?, onAudio: @escaping @MainActor (Data, Double) -> Void,
               onDone: @escaping @MainActor () -> Void) {
        spoken.append(text)
        if holds { done = onDone }
        Task { @MainActor in
            onAudio(Data([1, 0]), 22_050)
            if !self.holds { onDone() }
        }
    }

    func finish() { done?(); done = nil }
    func stop() { stops += 1; finish() }
}

@MainActor
private final class RingPlayback: SpeechPlaybackService {
    var isPlaying = false
    var ownershipIntent: VoiceAudioIntent = .standalonePlayback
    func start(sampleRate: Double) throws { isPlaying = true }
    func enqueuePCM16(_ data: Data, sampleRate: Double) throws -> Int { data.count / 2 }
    func playEncodedAudioData(_ data: Data) async throws {}
    func finish() throws {}
    func drain() async { isPlaying = false }
    func stop() { isPlaying = false }
}

@MainActor
private struct RingRig {
    let app: GuestApp
    let calls: GuestReminderCalls
    let session: GuestSession
    let mailbox: GuestFakeOwnerMailbox
    let clock: GuestTestClock
    let sound: RingSound
    let voice: RingVoice
    let audio: VoiceAudioSessionCoordinator
    let cover: RingCover
}

/// A dashboard's sign-in over the app.
@MainActor
private final class RingCover {
    var isOn = false
}

extension GuestAccessTests {
    static let ringID = "0123456789abcdef.1798322400"
    private static let arrivedRing = GuestArrivedReminder(id: ringID, bot: "furina", text: "Pick up the kids",
                                                          due: Date(timeIntervalSince1970: 1_798_322_400), chat: nil)

    @MainActor
    private func ringRig(active: Bool = true, onPhone: Bool = false,
                         ring: @escaping (RoomEnvelope.Opened) -> [(String, GuestJSON)] = { opened in
                             GuestAccessTests.ok(opened, .obj(["text": .string("Pick up the kids"), "bot": .string("furina"), "due": .int(1_798_322_400)]))
                         }) throws -> RingRig {
        let clock = GuestTestClock.real()
        var record = try Self.access()
        record.featureList = ["reminders"]
        let store = GuestAccessStore()
        XCTAssertTrue(store.save(record))
        let mailbox = GuestFakeOwnerMailbox(owner: try Self.keys("owner"), clock: clock, guest: record.keys)
        mailbox.respond = { $0.kind == "guest.ring" ? ring($0) : [] }
        let app = GuestApp(store: store, mailbox: { _ in mailbox })
        app.refresh()
        let session = try XCTUnwrap(app.session(ownerInbox: record.ownerInbox))
        let sound = RingSound(), voice = RingVoice(), cover = RingCover()
        let audio = VoiceAudioSessionCoordinator(session: SilentVoiceAudioSession(), hasEarpiece: true)
        audio.isOwnCallOn = { false }
        let calls = GuestReminderCalls(app: app, audio: audio, sound: sound,
                                       readout: GuestReadout(makeSynthesizer: { voice }, playback: RingPlayback()),
                                       now: { clock.now }, isActive: { active }, isOnPhone: { onPhone }, isCovered: { cover.isOn }, retryDelay: 0.05,
                                       clearNotifications: { _ in })
        addTeardownBlock { @MainActor in
            calls.close()
            session.stop()
        }
        return RingRig(app: app, calls: calls, session: session, mailbox: mailbox, clock: clock, sound: sound, voice: voice, audio: audio, cover: cover)
    }

    @MainActor
    private func offer(_ rig: RingRig, id: String = GuestAccessTests.ringID, seconds: TimeInterval = 60) {
        rig.calls.offer(id: id, bot: "furina", text: "Pick up the kids", until: rig.clock.now.addingTimeInterval(seconds), from: rig.session)
    }

    @MainActor
    private func settles(_ rig: RingRig, _ phase: GuestReminderCalls.Phase, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 where rig.calls.phase != phase { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(rig.calls.phase, phase, file: file, line: line)
    }

    private static func asked(_ mailbox: GuestFakeOwnerMailbox) -> [String] {
        mailbox.bodies("guest.ring").compactMap { $0["did"]?.string }
    }

    private static var missed: GuestReminderCalls.Phase { .notSaid("Missed reminder") }

    // MARK: - Answering

    @MainActor
    func testAReminderCallRingsAndSpeaksOnlyOnTheOwnersOK() async throws {
        let rig = try ringRig()
        offer(rig)
        XCTAssertFalse(rig.sound.on, "nothing rings before there's a screen to stop it on")
        rig.calls.shown()
        XCTAssertTrue(rig.sound.on)
        XCTAssertTrue(rig.audio.hasGuestCall)
        XCTAssertTrue(rig.voice.spoken.isEmpty)
        rig.calls.answer()
        XCTAssertFalse(rig.sound.on)
        await settles(rig, .said(cut: false))
        XCTAssertEqual(rig.voice.spoken, ["Pick up the kids"])
        XCTAssertEqual(Self.asked(rig.mailbox), ["answer"])
        XCTAssertEqual(rig.mailbox.bodies("guest.ring").last?["id"]?.string, Self.ringID)
        XCTAssertFalse(rig.audio.hasGuestCall, "the sound is let go")
        XCTAssertFalse(rig.audio.hasCaptureOwner, "no microphone")
    }

    @MainActor
    func testARefusedAnswerShowsWhyAndSpeaksNothing() async throws {
        for (code, words) in [("taken", "Answered on another device"), ("over", "Missed reminder"), ("gone", "This reminder was taken back.")] {
            let rig = try ringRig { opened in
                [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string(code)]))]
            }
            XCTAssertTrue(rig.session.update { $0.arrivedReminders = [Self.arrivedRing] })
            offer(rig)
            rig.calls.answer()
            await settles(rig, .notSaid(words))
            XCTAssertEqual(rig.session.access.arrivedReminders?.isEmpty ?? true, code == "gone", "its card goes only once it's taken back")
            XCTAssertTrue(rig.voice.spoken.isEmpty, code)
            XCTAssertEqual(rig.calls.ring?.text.isEmpty, code == "gone", "words taken back aren't shown")
            XCTAssertFalse(rig.audio.hasGuestCall)
        }
    }

    @MainActor
    func testDeclineEndsItAndTellsTheOwner() async throws {
        let rig = try ringRig()
        offer(rig)
        rig.calls.shown()
        rig.calls.decline()
        XCTAssertNil(rig.calls.ring)
        XCTAssertFalse(rig.sound.on)
        for _ in 0..<200 where Self.asked(rig.mailbox).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(Self.asked(rig.mailbox), ["decline"])
        XCTAssertTrue(rig.voice.spoken.isEmpty)
    }

    @MainActor
    func testNobodyAnsweringIsMissed() async throws {
        let rig = try ringRig()
        offer(rig)
        rig.calls.shown()
        rig.clock.advance(61)
        await settles(rig, Self.missed)
        XCTAssertFalse(rig.sound.on)
        XCTAssertEqual(rig.calls.ring?.text, "Pick up the kids", "still there to read")
        XCTAssertTrue(Self.asked(rig.mailbox).isEmpty)
    }

    @MainActor
    func testAnotherDeviceSettlingItStopsThisOne() async throws {
        let rig = try ringRig()
        offer(rig)
        rig.calls.shown()
        rig.calls.over(id: "ffffffffffffffff.1", outcome: "answered", from: rig.session)
        XCTAssertEqual(rig.calls.phase, .ringing, "another reminder's end")
        rig.calls.over(id: Self.ringID, outcome: "answered", from: rig.session)
        XCTAssertEqual(rig.calls.phase, .notSaid("Answered on another device"))
        XCTAssertFalse(rig.sound.on)
        XCTAssertEqual(rig.calls.ring?.text, "Pick up the kids")
    }

    @MainActor
    func testOneTakenBackWhileItRingsTakesItsWordsAndCardAlong() async throws {
        let rig = try ringRig()
        XCTAssertTrue(rig.session.update { $0.arrivedReminders = [Self.arrivedRing] })
        offer(rig)
        rig.calls.over(id: Self.ringID, outcome: "withdrawn", from: rig.session)
        XCTAssertEqual(rig.calls.phase, .notSaid("This reminder was taken back."))
        XCTAssertEqual(rig.calls.ring?.text, "")
        XCTAssertTrue(rig.session.access.arrivedReminders?.isEmpty ?? true)

        // Its words were still up to read, missed.
        let missed = try ringRig()
        offer(missed)
        missed.calls.shown()
        missed.clock.advance(61)
        await settles(missed, Self.missed)
        missed.calls.over(id: Self.ringID, outcome: "missed", from: missed.session)
        XCTAssertEqual(missed.calls.ring?.text, "Pick up the kids")
        missed.calls.over(id: Self.ringID, outcome: "withdrawn", from: missed.session)
        XCTAssertEqual(missed.calls.phase, .notSaid("This reminder was taken back."))
        XCTAssertEqual(missed.calls.ring?.text, "")

        // While its answer is on the way: whatever that says, it isn't read.
        let answering = try ringRig()
        offer(answering)
        answering.calls.answer()
        guard case .answering = answering.calls.phase else { return XCTFail("\(answering.calls.phase)") }
        answering.calls.over(id: Self.ringID, outcome: "withdrawn", from: answering.session)
        XCTAssertEqual(answering.calls.phase, .notSaid("This reminder was taken back."))
        XCTAssertEqual(answering.calls.ring?.text, "")
        XCTAssertFalse(answering.audio.hasGuestCall)
    }

    /// Heard before its card could be saved: the card doesn't come up later.
    @MainActor
    func testAReminderDoneWithBeforeItsCardStaysAway() throws {
        let rig = try ringRig()
        XCTAssertTrue(rig.session.dismissArrivedReminder(id: Self.ringID))
        XCTAssertTrue(rig.session.recordReminder(.obj(["id": .string(Self.ringID), "bot": .string("furina"),
                                                       "text": .string("Pick up the kids"), "due": .int(1_798_322_400)])))
        XCTAssertTrue(rig.session.access.arrivedReminders?.isEmpty ?? true)
    }

    // MARK: - Other calls

    /// CarPlay's screen keeps the app active with the phone locked: the notification rings then, not a sheet nobody sees.
    @MainActor
    func testWithOnlyCarPlayInFrontItsNotificationRings() {
        XCTAssertFalse(GuestReminderCalls.isInUse(active: true, onPhone: false, covered: false))
        XCTAssertFalse(GuestReminderCalls.isInUse(active: false, onPhone: true, covered: false))
        XCTAssertFalse(GuestReminderCalls.isInUse(active: true, onPhone: true, covered: true), "a dashboard's sign-in hides the sheet")
        XCTAssertTrue(GuestReminderCalls.isInUse(active: true, onPhone: true, covered: false))
        XCTAssertTrue(GuestReminderCalls.presentation(inUse: false).contains(.sound))
        XCTAssertFalse(GuestReminderCalls.presentation(inUse: true).contains(.sound))
    }

    @MainActor
    func testItNeverRingsOverAnotherCallOrInTheBackground() async throws {
        let phone = try ringRig(onPhone: true)
        offer(phone)
        XCTAssertNil(phone.calls.ring)

        let away = try ringRig(active: false)
        offer(away)
        XCTAssertNil(away.calls.ring)

        let late = try ringRig()
        offer(late, seconds: -1)
        XCTAssertNil(late.calls.ring)

        let busy = try ringRig()
        let other = try XCTUnwrap(busy.audio.claimGuestCall {})
        offer(busy)
        XCTAssertNil(busy.calls.ring)
        XCTAssertFalse(busy.calls.offer(tap(busy)), "its notification has to make the sound")
        XCTAssertNil(busy.calls.ring)
        // Answered on its notification meanwhile: the words show, unread, and the other call goes on.
        XCTAssertTrue(busy.calls.open(tap(busy), answer: true))
        XCTAssertEqual(busy.calls.phase, .notSaid(GuestReminderCalls.soundTaken))
        XCTAssertTrue(busy.audio.hasGuestCall)
        busy.audio.releaseGuestCall(other)
    }

    /// One rings already: the next one's notification makes its own sound, and tapped, it opens the guest home.
    @MainActor
    func testASecondRingLeavesTheFirstAloneAndIsNotSwallowed() async throws {
        let rig = try ringRig()
        offer(rig)
        rig.calls.shown()
        let first = tap(rig)
        let second = GuestRingTap(owner: first.owner, bot: first.bot, text: "Call the garage",
                                  ring: .init(id: "fedcba9876543210.1798322400", until: first.ring.until, over: nil))
        XCTAssertFalse(rig.calls.offer(second))
        XCTAssertFalse(rig.calls.open(second, answer: true))
        XCTAssertEqual(rig.calls.ring?.id, Self.ringID)
        XCTAssertEqual(rig.calls.phase, .ringing)
        XCTAssertTrue(rig.sound.on)
        XCTAssertTrue(Self.asked(rig.mailbox).isEmpty)
        XCTAssertTrue(rig.calls.offer(first), "the first one's own push stays silent")
    }

    /// A tap on a silent notification whose ring is up already quiets it too.
    @MainActor
    func testATapOnASilentNotificationQuietsTheRingThatIsUp() throws {
        let rig = try ringRig()
        offer(rig)
        rig.calls.shown()
        XCTAssertTrue(rig.sound.on)
        var silent = tap(rig)
        silent.isSilent = true
        XCTAssertTrue(rig.calls.open(silent, answer: false))
        XCTAssertEqual(rig.calls.phase, .ringing)
        XCTAssertFalse(rig.sound.on)
    }

    /// A push without a sound shows its ring without one, whichever half comes first.
    @MainActor
    func testASilentPushRingsWithoutASound() throws {
        for mailboxFirst in [false, true] {
            let rig = try ringRig()
            var silent = tap(rig)
            silent.isSilent = true
            if mailboxFirst {
                offer(rig)
                rig.calls.shown()
                XCTAssertTrue(rig.sound.on)
            }
            XCTAssertTrue(rig.calls.offer(silent))
            if !mailboxFirst { rig.calls.shown() }
            XCTAssertEqual(rig.calls.phase, .ringing)
            XCTAssertFalse(rig.sound.on)
        }
    }

    @MainActor
    func testTheOwnersCallTakingTheSoundStopsTheReading() async throws {
        let rig = try ringRig()
        rig.voice.holds = true
        offer(rig)
        rig.calls.answer()
        await settles(rig, .speaking)
        rig.audio.guestCallMustYield()
        XCTAssertEqual(rig.calls.phase, .notSaid(GuestReminderCalls.soundTaken))
        XCTAssertGreaterThan(rig.voice.stops, 0)
        XCTAssertFalse(rig.audio.hasGuestCall)
    }

    // MARK: - The grant

    @MainActor
    func testTakenBackOrSharedAnewClosesItInEachPhase() async throws {
        for shareAgain in [false, true] {
            for speaking in [false, true] {
                let rig = try ringRig()
                rig.voice.holds = true
                offer(rig)
                rig.calls.shown()
                if speaking {
                    rig.calls.answer()
                    await settles(rig, .speaking)
                }
                XCTAssertTrue(rig.session.update { access in
                    if shareAgain { access.botShares = ["furina": "another-share"] } else { access.bots.removeAll { $0.id == "furina" } }
                })
                for _ in 0..<100 where rig.calls.ring != nil { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertNil(rig.calls.ring, "again \(shareAgain), speaking \(speaking)")
                XCTAssertFalse(rig.sound.on)
                XCTAssertFalse(rig.audio.hasGuestCall)
            }
        }
    }

    @MainActor
    func testANotificationOfABotNoLongerSharedAnswersNothing() async throws {
        let rig = try ringRig()
        XCTAssertFalse(rig.calls.open(tap(rig, bot: "gone-bot"), answer: true))
        XCTAssertFalse(rig.calls.open(tap(rig, owner: String(repeating: "x", count: 43)), answer: true))
        XCTAssertNil(rig.calls.ring)
        XCTAssertTrue(Self.asked(rig.mailbox).isEmpty)
        // Its push: a bot this phone's list doesn't have can be one shared just now, so its notification makes its sound.
        XCTAssertFalse(rig.calls.offer(tap(rig, bot: "gone-bot")))
        XCTAssertNil(rig.calls.ring)
    }

    /// Taken back and shared again: a notification from before answers nothing under the new sharing, and shows no words.
    @MainActor
    func testANotificationFromAnEarlierSharingAnswersNothing() async throws {
        let rig = try ringRig()
        rig.calls.tookBack(["furina"], from: rig.session)
        XCTAssertFalse(rig.calls.open(tap(rig), answer: true))
        XCTAssertTrue(rig.calls.offer(tap(rig)), "a push from before makes no sound")
        offer(rig)
        XCTAssertNil(rig.calls.ring)
        // One that came round since is the new sharing's.
        let later = "0123456789abcdef.\(Int(rig.clock.now.timeIntervalSince1970) + 5)"
        offer(rig, id: later)
        XCTAssertEqual(rig.calls.ring?.id, later)
    }

    @MainActor
    func testTheOwnersNewListSaysWhichBotsWereTakenBack() async throws {
        let (_, session, _, _, _) = try remindersFixture(respond: { opened in
            Self.ok(opened, .obj(["bots": .array([.obj(["id": .string("nahida"), "name": .string("Nahida")])])]))
        })
        session.start()
        defer { session.stop() }
        var gone: [Set<String>] = []
        session.onBotsTakenBack = { gone.append($0) }
        await session.refreshBots()
        XCTAssertEqual(gone, [["furina"]])
    }

    @MainActor
    func testLeavingClosesItAtOnceAndOpensNoOther() async throws {
        let rig = try ringRig()
        offer(rig)
        let leave = Task { await rig.session.leave() }
        for _ in 0..<100 where rig.calls.ring != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(rig.calls.ring)
        XCTAssertTrue(rig.session.leaving, "before the owner has answered")
        XCTAssertFalse(rig.calls.open(tap(rig), answer: true))
        XCTAssertNil(rig.calls.ring)
        rig.clock.advance(60)
        _ = await leave.value
    }

    // MARK: - Its notification

    /// The push and the mailbox each bring it: once it's settled, the later one never rings.
    @MainActor
    func testOneSettledHereNeverRingsAgainFromItsOtherHalf() async throws {
        let answered = try ringRig()
        offer(answered)
        answered.calls.answer()
        await settles(answered, .said(cut: false))
        answered.calls.close()
        XCTAssertFalse(answered.calls.open(tap(answered), answer: false))
        XCTAssertNil(answered.calls.ring)

        let declined = try ringRig()
        await declined.calls.decline(tap(declined))
        offer(declined)
        XCTAssertNil(declined.calls.ring, "declined on its notification before the mailbox had it")

        let elsewhere = try ringRig()
        elsewhere.calls.over(id: Self.ringID, outcome: "answered", from: elsewhere.session)
        XCTAssertFalse(elsewhere.calls.open(tap(elsewhere), answer: false))
        XCTAssertNil(elsewhere.calls.ring)

        // Not settled: the owner couldn't be reached, so its notification can be tried again.
        let unreached = try ringRig { opened in
            [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
        }
        offer(unreached)
        unreached.calls.answer()
        for _ in 0..<300 where unreached.calls.phase == .answering(asked: true) { try await Task.sleep(for: .milliseconds(20)) }
        unreached.calls.close()
        XCTAssertTrue(unreached.calls.open(tap(unreached), answer: false))
    }

    /// Behind a dashboard's sign-in nothing is asked or read aloud: Answer waits for its screen.
    @MainActor
    func testAnsweredBehindASignInItWaitsForItsScreen() async throws {
        let rig = try ringRig()
        offer(rig)
        rig.calls.shown()
        rig.cover.isOn = true
        rig.calls.covered()
        XCTAssertFalse(rig.sound.on)
        XCTAssertTrue(rig.calls.open(tap(rig), answer: true))
        rig.calls.shown()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(rig.calls.phase, .answering(asked: false))
        XCTAssertTrue(Self.asked(rig.mailbox).isEmpty)
        XCTAssertTrue(rig.voice.spoken.isEmpty)
        rig.cover.isOn = false
        rig.calls.shown()
        await settles(rig, .said(cut: false))
        XCTAssertEqual(Self.asked(rig.mailbox), ["answer"])
        XCTAssertEqual(rig.voice.spoken.count, 1)
    }

    /// Its minute ends, or another device settles it, before that screen is back: nothing is asked, and the sound is free.
    @MainActor
    func testAnAnswerStillWaitingForItsScreenEndsWithTheRing() async throws {
        for elsewhere in [false, true] {
            let rig = try ringRig()
            rig.cover.isOn = true
            XCTAssertTrue(rig.calls.open(tap(rig), answer: true))
            XCTAssertTrue(rig.audio.hasGuestCall)
            if elsewhere { rig.calls.over(id: Self.ringID, outcome: "answered", from: rig.session) } else { rig.clock.advance(61) }
            await settles(rig, elsewhere ? .notSaid("Answered on another device") : Self.missed)
            XCTAssertFalse(rig.audio.hasGuestCall)
            rig.cover.isOn = false
            rig.calls.shown()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(Self.asked(rig.mailbox).isEmpty)
        }
    }

    /// The push alone, with the mailbox out of reach: Conduit in use rings from it, else its notification does.
    @MainActor
    func testItsPushRingsOnItsOwn() throws {
        let rig = try ringRig()
        XCTAssertTrue(rig.calls.offer(tap(rig)))
        XCTAssertEqual(rig.calls.ring?.id, Self.ringID)
        XCTAssertEqual(rig.calls.phase, .ringing)
        offer(rig)  // the mailbox, later
        rig.calls.decline()
        XCTAssertTrue(rig.calls.offer(tap(rig)), "settled: its notification stays silent")
        XCTAssertNil(rig.calls.ring)

        let away = try ringRig(active: false)
        XCTAssertFalse(away.calls.offer(tap(away)))
        XCTAssertNil(away.calls.ring)
        let gone = try ringRig()
        XCTAssertTrue(gone.calls.offer(tap(gone, owner: String(repeating: "x", count: 43))), "no longer its guest: nothing to answer")
        XCTAssertNil(gone.calls.ring)
    }

    @MainActor
    func testASignInComingOverItEndsTheReading() async throws {
        let rig = try ringRig()
        rig.voice.holds = true
        offer(rig)
        rig.calls.answer()
        await settles(rig, .speaking)
        rig.calls.covered()
        XCTAssertEqual(rig.calls.phase, .said(cut: true))
        XCTAssertGreaterThan(rig.voice.stops, 0)

        // It came up while the owner's Hermes was asked: answered, never read aloud.
        let asked = try ringRig()
        offer(asked)
        asked.calls.answer()
        asked.cover.isOn = true
        await settles(asked, .said(cut: true))
        XCTAssertTrue(asked.voice.spoken.isEmpty)
    }

    @MainActor
    func testAnAnswerThatDidNotGetThroughCanBeTriedAgainOnItsOpenScreen() async throws {
        var reachable = false
        let rig = try ringRig { opened in
            reachable ? Self.ok(opened, .obj(["text": .string("Pick up the kids"), "bot": .string("furina"), "due": .int(1_798_322_400)]))
                : [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
        }
        offer(rig)
        rig.calls.answer()
        for _ in 0..<300 where rig.calls.phase == .answering(asked: true) { try await Task.sleep(for: .milliseconds(20)) }
        guard case .notSaid = rig.calls.phase else { return XCTFail("\(rig.calls.phase)") }
        reachable = true
        XCTAssertTrue(rig.calls.open(tap(rig), answer: true))
        await settles(rig, .said(cut: false))
        XCTAssertEqual(Self.asked(rig.mailbox), ["answer", "answer"])
        // Read aloud now: another tap asks nothing.
        XCTAssertTrue(rig.calls.open(tap(rig), answer: true))
        XCTAssertEqual(rig.calls.phase, .said(cut: false))
        XCTAssertEqual(Self.asked(rig.mailbox).count, 2)
    }

    @MainActor
    func testADeclineTheOwnerDidNotHearIsSaidAgain() async throws {
        var tries = 0
        let rig = try ringRig { opened in
            tries += 1
            return tries < 8 ? [("guest.reply", .obj(["req": opened.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))]
                : Self.ok(opened, .obj([:]))
        }
        offer(rig)
        rig.calls.decline()
        for _ in 0..<500 where tries < 8 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(Self.asked(rig.mailbox), Array(repeating: "decline", count: 8), "and no more once it's heard")

        // Taken back meanwhile: nothing more is said about it.
        let gone = try ringRig { [("guest.reply", .obj(["req": $0.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))] }
        offer(gone)
        gone.calls.decline()
        for _ in 0..<300 where Self.asked(gone.mailbox).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(gone.session.update { access in access.bots.removeAll { $0.id == "furina" } })
        try await Task.sleep(for: .milliseconds(400))
        let said = Self.asked(gone.mailbox).count
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(Self.asked(gone.mailbox).count, said)
    }

    /// The manager only borrows the app: a decline still being tried again must hold it.
    @MainActor
    func testADeclineStillBeingToldOutlivesWhoeverHeldTheApp() async throws {
        weak var app: GuestApp?
        var mailbox: GuestFakeOwnerMailbox?
        do {
            let rig = try ringRig { [("guest.reply", .obj(["req": $0.body["req"] ?? .null, "ok": .bool(false), "code": .string("unavailable")]))] }
            app = rig.app
            mailbox = rig.mailbox
            offer(rig)
            rig.calls.decline()
        }
        let asked = { mailbox.map { Self.asked($0).count } ?? 0 }
        for _ in 0..<300 where asked() < 3 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThanOrEqual(asked(), 3)
        XCTAssertNotNil(app)
    }

    @MainActor
    func testDeclineWaitsForAKeychainThatCannotBeReadYet() async throws {
        let rig = try ringRig(active: false)
        let its = tap(rig)
        var reads = 0
        await rig.calls.decline(delay: 0.01, tries: 5) { reads += 1; return reads < 3 ? nil : its }
        XCTAssertEqual(Self.asked(rig.mailbox), ["decline"])
        await rig.calls.decline(delay: 0.01, tries: 3) { nil }
        XCTAssertEqual(Self.asked(rig.mailbox), ["decline"])
        XCTAssertNil(rig.calls.ring)
    }

    @MainActor
    func testAScreenThatComesUpTooLateSaysMissedWithoutRinging() throws {
        let rig = try ringRig()
        offer(rig)
        rig.clock.advance(61)
        rig.calls.shown()
        XCTAssertEqual(rig.calls.phase, Self.missed)
        XCTAssertEqual(rig.sound.starts, 0)
    }

    /// Just after a launch the Keychain may not be readable: Answer still answers once it is.
    @MainActor
    func testAnswerWaitsForAKeychainThatCannotBeReadYet() async throws {
        let rig = try ringRig()
        let app = rig.app, answer = tap(rig)
        var reads = 0, opened = 0, other = 0
        app.openRingTapped(answer: true, with: rig.calls, delay: 0.01, tries: 5, read: { reads += 1; return reads < 3 ? nil : answer },
                           opened: { opened += 1 }, otherwise: { other += 1 })
        for _ in 0..<200 where rig.calls.ring == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(rig.calls.ring?.id, Self.ringID)
        XCTAssertEqual(rig.calls.phase, .answering(asked: false))
        rig.calls.close()

        // Never readable, it opens as any guest's notification does; a newer tap takes its place.
        app.openRingTapped(answer: true, with: rig.calls, delay: 0.01, tries: 3, read: { nil }, otherwise: { other += 1 })
        for _ in 0..<200 where other == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual([reads, opened, other], [3, 1, 1])
        app.openRingTapped(answer: true, with: rig.calls, delay: 0.05, tries: 3, read: { nil }, otherwise: { other += 1 })
        app.standDownTap()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(other, 1)
    }

    @MainActor
    private func tap(_ rig: RingRig, bot: String = "furina", owner: String? = nil) -> GuestRingTap {
        GuestRingTap(owner: owner ?? rig.session.access.ownerInbox, bot: bot, text: "Pick up the kids",
                     ring: .init(id: Self.ringID, until: rig.clock.now.addingTimeInterval(60), over: nil))
    }

    @MainActor
    func testAnswerOnTheNotificationWaitsForItsScreenAndAsksOnce() async throws {
        let rig = try ringRig(active: false)
        XCTAssertTrue(rig.calls.open(tap(rig), answer: true))
        XCTAssertEqual(rig.calls.phase, .answering(asked: false))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(Self.asked(rig.mailbox).isEmpty, "behind a sign-in nothing is answered or spoken")
        rig.calls.shown()
        XCTAssertTrue(rig.calls.open(tap(rig), answer: true))
        await settles(rig, .said(cut: false))
        XCTAssertEqual(Self.asked(rig.mailbox), ["answer"])
        XCTAssertEqual(rig.voice.spoken.count, 1)
    }

    @MainActor
    func testDeclineOnTheNotificationNeedsNoScreen() async throws {
        let rig = try ringRig(active: false)
        await rig.calls.decline(tap(rig))
        XCTAssertEqual(Self.asked(rig.mailbox), ["decline"])
        XCTAssertNil(rig.calls.ring)
    }

    func testOnlyAGuestsPushRingsAndASilentOneStaysSilent() throws {
        let until = Date().addingTimeInterval(60)
        let ring: [String: Any] = ["id": Self.ringID, "until": Int(until.timeIntervalSince1970)]
        XCTAssertNil(GuestRingNotifications.ring(["ring": ring]))
        XCTAssertNil(GuestRingNotifications.ring(["guest": "g", "ring": ["id": "../x", "until": 5]]))
        let read = try XCTUnwrap(GuestRingNotifications.ring(["guest": "g", "ring": ring]))

        let content = UNMutableNotificationContent()
        content.sound = .default
        GuestRingNotifications.apply(read, to: content)
        XCTAssertEqual(content.categoryIdentifier, GuestRingNotifications.categoryIdentifier)
        XCTAssertNotEqual(content.sound, .default)

        let silent = UNMutableNotificationContent()
        GuestRingNotifications.apply(read, to: silent)
        XCTAssertNil(silent.sound)

        for (outcome, words) in [("missed", "Missed reminder"), ("answered", "Answered on another device"), ("new_one", "This reminder is over.")] {
            let over = UNMutableNotificationContent()
            over.body = "Pick up the kids"
            GuestRingNotifications.apply(.init(id: Self.ringID, until: until, over: outcome), to: over)
            XCTAssertEqual(over.categoryIdentifier, "", "no Answer on one that's over")
            XCTAssertEqual(over.subtitle, words)
            XCTAssertEqual(over.body, "Pick up the kids")
        }
        let category = GuestRingNotifications.category()
        XCTAssertEqual(category.actions.map(\.identifier),
                       [GuestRingNotifications.answerActionIdentifier, GuestRingNotifications.declineActionIdentifier])
        XCTAssertTrue(category.actions[0].options.contains(.foreground))
        XCTAssertFalse(category.actions[1].options.contains(.foreground))
    }

    func testTheRingIsInTheAppAndShortEnoughForIOS() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "guest-reminder-ring", withExtension: "wav"))
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertLessThan(Double(size - 44) / 32_000, 30)
        // The extension sets it: iOS looks there for a notification it changed. The nightly's build has no
        // extensions; scripts/tests/test_notification_extension_sounds.py checks what they're built from.
        guard let plugIn = Bundle(url: Bundle.main.bundleURL.appendingPathComponent("PlugIns/ConduitNotificationService.appex")) else { return }
        XCTAssertNotNil(plugIn.url(forResource: "guest-reminder-ring", withExtension: "wav"))
    }

    // MARK: - The mailbox

    @MainActor
    func testAReminderEnvelopeRingsOnceAndKeepsItsCard() throws {
        let (_, session, mailbox, _, _) = try remindersFixture()
        var seq = 0
        func hear(_ kind: String, _ body: GuestJSON) throws {
            seq += 1
            session.handle(try mailbox.sealedForGuest(kind: kind, body: body, link: session.access.deviceID, seq: seq))
        }
        var rang: [String] = [], over: [String] = []
        session.onRing = { id, _, _, _ in rang.append(id) }
        session.onRingOver = { _, outcome in over.append(outcome) }
        func body(_ id: String, ring: GuestJSON?) -> GuestJSON {
            var members: [GuestJSON.Member] = [.init("id", .string(id)), .init("bot", .string("furina")), .init("text", .string("Tea")),
                                               .init("due", .int(1_798_322_400))]
            if let ring { members.append(.init("ring", ring)) }
            return .object(members)
        }
        let until = GuestJSON.obj(["until": .int(1_798_322_460)])
        try hear("guest.reminder", body(Self.ringID, ring: until))
        try hear("guest.reminder", body(Self.ringID, ring: until))
        XCTAssertEqual(rang, [Self.ringID], "a redelivery never rings again")
        try hear("guest.reminder", body("1111111111111111.5", ring: nil))
        try hear("guest.reminder", body("2222222222222222.5", ring: .obj(["until": .int(5), "over": .string("answered")])))
        XCTAssertEqual(rang.count, 1)
        XCTAssertEqual(session.access.arrivedReminders?.count, 3)
        // One that isn't kept (no due time) never rings: it would again each time it's read.
        try hear("guest.reminder", .obj(["id": .string("3333333333333333.5"), "bot": .string("furina"), "text": .string("Tea"), "ring": until]))
        XCTAssertEqual(rang.count, 1)
        try hear("guest.ring_over", .obj(["id": .string(Self.ringID), "outcome": .string("missed")]))
        XCTAssertEqual(over, ["missed"])
        XCTAssertEqual(session.access.arrivedReminders?.count, 3)
        try hear("guest.ring_over", .obj(["id": .string(Self.ringID), "outcome": .string("withdrawn")]))
        XCTAssertEqual(session.access.arrivedReminders?.contains { $0.id == Self.ringID }, false, "taken back: its card goes")
    }

    @MainActor
    func testTheAppSaysItRingsWithItsZone() async throws {
        let (_, session, mailbox, _, _) = try remindersFixture(respond: { Self.remindersOK($0, []) })
        session.start()
        defer { session.stop() }
        // Nothing here rings for it (the Watch's session): it never says so.
        _ = try await session.reminders()
        XCTAssertNil(mailbox.sent.last?.opened.body["rings"])
        session.onRing = { _, _, _, _ in }
        _ = try await session.reminders()
        XCTAssertEqual(mailbox.sent.last?.opened.body["rings"]?.bool, true)
        let row = try XCTUnwrap(GuestReminderRow(json: Self.reminderRow(how: "call")))
        XCTAssertEqual(row.how, .call)
        XCTAssertEqual(GuestReminders.howText(row.how, language: .source), "Rings and reads aloud")
    }
}

// MARK: - Beside a bot's ask to read this device (stage 6) and a tapped notification

@MainActor
private final class RingPhone: GuestPhoneReading {
    private(set) var reads = 0
    func isAllowed(_ kind: GuestPhoneKind) -> Bool { true }
    func requestAccess(_ kind: GuestPhoneKind) async -> Bool { true }
    func read(_ ask: GuestPhoneAsk) async -> GuestJSON? {
        reads += 1
        return .obj(["location": .obj([:])])
    }
}

/// The three sheets as RootView has them.
private struct RingBesideAsk: View {
    let appState: AppState
    let app: GuestApp
    let calls: GuestReminderCalls
    let desk: GuestPhoneDesk

    var body: some View {
        Color.clear
            .modifier(GuestTapHost(appState: appState, guestApp: app, isPrimaryWindow: true, rootIsHome: false))
            .modifier(GuestPhoneAskHost(appState: appState, desk: desk, isPrimaryWindow: true))
            .modifier(GuestRingHost(appState: appState, calls: calls, isPrimaryWindow: true))
    }
}

private struct SheetItem: Identifiable, Equatable {
    let id = UUID()
}

@MainActor
private final class SheetItems: ObservableObject {
    @Published var under: SheetItem?
    @Published var over: SheetItem?
}

private struct TwoSheets: View {
    @ObservedObject var items: SheetItems

    var body: some View {
        Color.clear
            .sheetAboveAll(item: $items.under) { _ in Text(verbatim: "under") }
            .sheetAboveAll(item: $items.over) { _ in Text(verbatim: "over") }
    }
}

@MainActor
private struct AskRig {
    let ring: RingRig
    let desk: GuestPhoneDesk
    let phone: RingPhone
    let window: UIWindow
    /// Its own for each test: SheetAboveAll shows an item once, and a window closed mid-animation can leave its id behind.
    let ask = "ask-" + UUID().uuidString.lowercased()

    /// Sheets on screen, one over the other.
    var sheets: Int {
        var count = 0, top = window.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { count += 1; top = next }
        return count
    }
    var answers: [GuestJSON] { ring.mailbox.bodies("guest.phone.answer") }
}

extension GuestAccessTests {
    /// Both sheets on screen for real, for one guest whose bot may ask for the location.
    @MainActor
    private func askRig() throws -> AskRig {
        let rig = try ringRig()
        rig.mailbox.respond = { opened in
            switch opened.kind {
            case "guest.ring": return Self.ok(opened, .obj(["text": .string("Pick up the kids"), "bot": .string("furina"), "due": .int(1_798_322_400)]))
            case "guest.phone.answer": return Self.ok(opened, .obj([:]))
            default: return []
            }
        }
        let grant = String(repeating: "a", count: 64)
        XCTAssertTrue(rig.session.update { access in
            access.featureList = ["reminders", "phone"]
            access.phoneChoices = ["furina": GuestPhoneChoices(grant: grant, share: access.botShares?["furina"], kinds: [.location])]
            access.openTurns = [GuestOpenTurn(turn: "t_phone_0001", chat: "c_1", bot: "furina", text: "Where am I?", lastContiguous: -1,
                                              sentAt: rig.clock.now, retryOf: nil, share: access.botShares?["furina"])]
        })
        let phone = RingPhone()
        let desk = GuestPhoneDesk(reader: phone, defaults: makeScratchDefaults("RingBesideAsk"), now: { rig.clock.now }, place: { .front })
        desk.attach(rig.session)
        let appState = AppState(defaults: makeScratchDefaults("RingBesideAskApp"), loadSavedConnection: false, dashboardRegistry: SavedDashboardRegistry())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: RingBesideAsk(appState: appState, app: rig.app, calls: rig.calls, desk: desk)
                                                            .environmentObject(appState))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            rig.app.standDownTap()
            try? await Task.sleep(for: .seconds(1))  // whatever is still closing
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        return AskRig(ring: rig, desk: desk, phone: phone, window: window)
    }

    @MainActor
    private func putAsk(_ rig: AskRig, ends: TimeInterval = 600) throws {
        let ask = try XCTUnwrap(GuestPhoneAsk(json: .obj([
            "ask": .string(rig.ask), "turn": .string("t_phone_0001"), "chat": .string("c_1"), "bot": .string("furina"),
            "grant": .string(String(repeating: "a", count: 64)), "kind": .string("location"), "audience": .string("private"),
            "until": .int(Int(rig.ring.clock.now.addingTimeInterval(ends).timeIntervalSince1970))])))
        rig.ring.session.onPhoneAsk?(ask)
    }

    @MainActor
    private func holds(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ check: () -> Bool) async {
        for _ in 0..<400 where !check() { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(check(), what, file: file, line: line)
    }

    /// The ask is still up, still unanswered, a while after what the ring just did.
    @MainActor
    private func staysAsked(_ rig: AskRig, file: StaticString = #filePath, line: UInt = #line) async {
        try? await Task.sleep(for: .seconds(2))
        XCTAssertEqual(rig.desk.question?.id, rig.ask, file: file, line: line)
        XCTAssertTrue(rig.answers.isEmpty, "a ring answered the ask", file: file, line: line)
        XCTAssertEqual(rig.phone.reads, 0, file: file, line: line)
        await holds("the ask is on screen", file: file, line: line) { rig.sheets == 1 }
    }

    /// The ask came over a ring, which then ends: iOS takes the ask's sheet down with it, and it comes back unanswered.
    @MainActor
    func testARingEndingUnderAPhoneAskLeavesTheAskToTheGuest() async throws {
        let rig = try askRig()
        offer(rig.ring, seconds: 600)
        await holds("the ring is on screen") { rig.sheets == 1 }
        try putAsk(rig)
        await holds("the ask is over it") { rig.sheets == 2 }
        rig.ring.calls.decline()
        await staysAsked(rig)
        XCTAssertNil(rig.ring.calls.ring)
        rig.desk.choose(.once, for: rig.ask)
        await holds("the guest's own answer counts") { rig.answers.count == 1 }
        XCTAssertEqual(rig.answers.first?["ok"]?.bool, true)
        XCTAssertEqual(rig.phone.reads, 1)
        XCTAssertEqual(Self.asked(rig.ring.mailbox), ["decline"])
    }

    /// A ring over an ask: Answer and Done are the ring's alone.
    @MainActor
    func testAnsweringARingOverAPhoneAskAnswersOnlyTheRing() async throws {
        let rig = try askRig()
        try putAsk(rig)
        await holds("the ask is on screen") { rig.sheets == 1 }
        offer(rig.ring, seconds: 600)
        await holds("the ring is over it") { rig.sheets == 2 }
        rig.ring.calls.answer()
        await settles(rig.ring, .said(cut: false))
        XCTAssertEqual(rig.desk.question?.id, rig.ask)
        rig.ring.calls.close()
        await staysAsked(rig)
        XCTAssertEqual(Self.asked(rig.ring.mailbox), ["answer"])
        rig.desk.choose(.deny, for: rig.ask)
        await holds("the guest's own no counts") { rig.answers.count == 1 }
        XCTAssertEqual(rig.answers.first?["code"]?.string, "denied")
    }

    /// The other way round: an ask running out under a ring neither answers nor ends the ring.
    @MainActor
    func testAPhoneAskRunningOutUnderARingLeavesItRinging() async throws {
        let rig = try askRig()
        try putAsk(rig, ends: 60)
        await holds("the ask is on screen") { rig.sheets == 1 }
        offer(rig.ring, seconds: 600)
        await holds("the ring is over it") { rig.sheets == 2 }
        rig.ring.clock.advance(120)
        await holds("the ask is over") { rig.desk.question == nil }
        try? await Task.sleep(for: .seconds(2))
        await holds("the ring is back on screen") { rig.sheets == 1 }
        XCTAssertEqual(rig.ring.calls.ring?.id, Self.ringID)
        XCTAssertEqual(rig.ring.calls.phase, .ringing)
        XCTAssertTrue(Self.asked(rig.ring.mailbox).isEmpty)
        XCTAssertEqual(rig.phone.reads, 0)
    }

    /// A sign-in that comes and goes takes a ring's sheet away and wants it back before it has closed: it shows again.
    @MainActor
    func testASheetWantedBackWhileItClosesShowsAgain() async throws {
        let items = SheetItems()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: TwoSheets(items: items))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        func sheets() -> Int {
            var count = 0, top = window.rootViewController
            while let next = top?.presentedViewController, !next.isBeingDismissed { count += 1; top = next }
            return count
        }
        items.under = SheetItem()
        await holds("one is up") { sheets() == 1 }
        let over = SheetItem()
        items.over = over
        await holds("the other is over it") { sheets() == 2 }
        try await Task.sleep(for: .seconds(1))
        items.over = nil
        await holds("it's closing") { sheets() == 1 }
        items.over = over
        await holds("it's back") { sheets() == 2 }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(items.over, over)
        XCTAssertEqual(sheets(), 2)
        // Closed for good stays closed.
        items.over = nil
        try await Task.sleep(for: .seconds(2))
        XCTAssertNil(items.over)
        XCTAssertEqual(sheets(), 1)
    }

    /// A chat tapped open over both: neither is answered, by its opening or its closing.
    @MainActor
    func testATappedChatOverARingAndAPhoneAskAnswersNeither() async throws {
        let rig = try askRig()
        try putAsk(rig)
        await holds("the ask is on screen") { rig.sheets == 1 }
        offer(rig.ring, seconds: 600)
        await holds("the ring is over it") { rig.sheets == 2 }
        let app = rig.ring.app
        let route = GuestRoute(owner: rig.ring.session.access.ownerInbox, bot: "furina", chat: "c_1")
        app.open(route)
        await holds("the chat is over both") { rig.sheets == 3 && app.tapScreenChat == app.bound(route) }
        for step in ["opened", "closed"] {
            try? await Task.sleep(for: .seconds(2))
            XCTAssertEqual(rig.desk.question?.id, rig.ask, step)
            XCTAssertTrue(rig.answers.isEmpty, step)
            XCTAssertEqual(rig.phone.reads, 0, step)
            XCTAssertEqual(rig.ring.calls.ring?.id, Self.ringID, step)
            XCTAssertEqual(rig.ring.calls.phase, .ringing, step)
            XCTAssertTrue(Self.asked(rig.ring.mailbox).isEmpty, step)
            guard step == "opened" else { break }
            app.closeTapScreen()
            await holds("both are back") { rig.sheets == 2 }
        }
        rig.ring.calls.decline()
        await staysAsked(rig)
        XCTAssertNil(app.tapScreen, "a declined ring opens no chat")
    }

    /// A ring, then an ask, over a tapped chat: answering them leaves that chat the one that's open.
    @MainActor
    func testARingAndAPhoneAskOverATappedChatLeaveItOpen() async throws {
        let rig = try askRig()
        let app = rig.ring.app
        let route = GuestRoute(owner: rig.ring.session.access.ownerInbox, bot: "furina", chat: "c_1")
        app.open(route)
        await holds("the chat is on screen") { rig.sheets == 1 && app.tapScreenChat == app.bound(route) }
        let screen = app.tapScreen
        offer(rig.ring, seconds: 600)
        await holds("the ring is over it") { rig.sheets == 2 }
        rig.ring.calls.answer()
        await settles(rig.ring, .said(cut: false))
        rig.ring.calls.close()
        await holds("the ring is gone") { rig.sheets == 1 }
        try putAsk(rig)
        await holds("the ask is over the chat") { rig.sheets == 2 }
        XCTAssertTrue(rig.answers.isEmpty)
        rig.desk.choose(.once, for: rig.ask)
        await holds("the guest's own answer counts") { rig.answers.count == 1 && rig.sheets == 1 }
        XCTAssertEqual(rig.answers.first?["ok"]?.bool, true)
        XCTAssertEqual(rig.phone.reads, 1)
        XCTAssertEqual(Self.asked(rig.ring.mailbox), ["answer"])
        XCTAssertEqual(app.tapScreen, screen)
        XCTAssertEqual(app.tapScreenChat, app.bound(route), "the later answers went nowhere else")
    }
}
