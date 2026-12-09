//
//  HermesAutoAnswerTests.swift
//  ConduitTests
//
//  "Answer automatically" for calls from Hermes (issue 3421). In
//  VoiceConversationControllerTests, like HermesRingtoneTests.swift, as the
//  unit suite is at its class cap.
//

import AVFAudio
import CallKit
import XCTest
@testable import Conduit

extension VoiceConversationControllerTests {
    private func autoAnswerDefaults(_ name: String = #function) -> UserDefaults {
        let suite = "HermesAutoAnswerTests.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testCallsAnswerByHandUntilAWaitIsPicked() {
        let store = HermesAutoAnswerStore(defaults: autoAnswerDefaults())
        XCTAssertEqual(store.choice(profile: "furina"), .off)
        XCTAssertNil(HermesAutoAnswer.off.delay)
        // A wait a later build offers and this one doesn't.
        store.defaults.set([HermesAutoAnswerStore.bot("furina"): 7], forKey: HermesAutoAnswerStore.botsKey)
        XCTAssertEqual(store.choice(profile: "furina"), .off)
    }

    func testEachBotKeepsItsOwnAutoAnswer() {
        let store = HermesAutoAnswerStore(defaults: autoAnswerDefaults())
        store.set(.after5, profile: "Furina")
        XCTAssertEqual(store.choice(profile: "furina"), .after5, "A bot is its profile, as for its contact's address")
        XCTAssertEqual(store.choice(profile: "furina").delay, .seconds(5))
        XCTAssertEqual(store.choice(profile: "nova"), .off, "Other bots still ring until answered")
        store.set(.after3, profile: nil)
        XCTAssertEqual(store.choice(profile: nil), .after3, "The main profile has its own")
        XCTAssertEqual(store.choice(profile: "default"), .after3, "Settings names the main profile; its call may name none")
        XCTAssertEqual(store.choice(profile: " "), .after3)
        XCTAssertEqual(store.choice(profile: "furina"), .after5)
        store.set(.off, profile: "furina")
        store.set(.off, profile: nil)
        XCTAssertNil(store.defaults.object(forKey: HermesAutoAnswerStore.botsKey), "Nothing kept once every bot is off")
    }

    func testCallsStartOnTheEarpieceUntilStartOnTheSpeakerIsOn() {
        let start = HermesCallSpeakerStart(defaults: autoAnswerDefaults())
        XCTAssertFalse(start.isOn, "A call from Hermes starts where a phone call does")
        start.isOn = true
        XCTAssertTrue(start.isOn)
        XCTAssertTrue(HermesCallSpeakerStart(defaults: start.defaults).isOn, "Kept on this iPhone")
        start.isOn = false
        XCTAssertNil(start.defaults.object(forKey: HermesCallSpeakerStart.key), "Nothing kept once it's off")
    }

    func testAnAnsweredCallMovesToTheSpeakerForEitherReason() {
        XCTAssertNil(HermesNativeCalls.speakerMoveNote(answeredItself: false, startsOnSpeaker: false), "A call answered by hand starts on the earpiece")
        XCTAssertEqual(HermesNativeCalls.speakerMoveNote(answeredItself: false, startsOnSpeaker: true), "Start on the speaker: on the speaker")
        XCTAssertEqual(HermesNativeCalls.speakerMoveNote(answeredItself: true, startsOnSpeaker: false), "Answered by itself: on the speaker")
        XCTAssertEqual(HermesNativeCalls.speakerMoveNote(answeredItself: true, startsOnSpeaker: true), "Answered by itself: on the speaker", "Answering by itself names the move")
    }

    /// The move is made before CallKit's audio so its Speaker button can
    /// follow, and only from the earpiece: a headset or the car keeps it.
    func testTheEarlySpeakerMoveIsOnlyFromTheEarpiece() {
        XCTAssertEqual(HermesNativeCalls.earlySpeakerMoveNote("Start on the speaker: on the speaker", onEarpiece: true),
                       "Start on the speaker: on the speaker (before the call's audio)")
        XCTAssertNil(HermesNativeCalls.earlySpeakerMoveNote("Start on the speaker: on the speaker", onEarpiece: false), "A headset, Bluetooth or the car keeps the call")
        XCTAssertNil(HermesNativeCalls.earlySpeakerMoveNote(nil, onEarpiece: true), "A call answered by hand stays on the earpiece")
    }

    func testACallNamesItsChatByEveryIdItCarries() {
        XCTAssertEqual(AppState.callChatIDs(sessionId: "rt_1", durableSessionID: "stored_1", callSessionIDs: ["rt_1", "rt_0", ""]),
                       ["rt_1", "stored_1", "rt_0"], "The push's id, its durable one and the call's, once each")
        XCTAssertEqual(AppState.callChatIDs(sessionId: "", durableSessionID: nil, callSessionIDs: []), [], "An empty id names no chat")
    }

    func testAnAnsweredCallPlaysItsConnectingToneUntilItsVoiceOpens() {
        var plays = 0
        var stops = 0
        let tone = HermesCallConnectingTone(player: {
            plays += 1
            return { stops += 1 }
        })
        tone.stop("voice opening")
        XCTAssertEqual(stops, 0, "Nothing to stop before the call's audio is on")
        tone.start()
        tone.start()
        XCTAssertTrue(tone.isPlaying)
        XCTAssertEqual(plays, 1, "One tone per call, however often it's asked for")
        tone.stop("voice opening")
        tone.stop("call ended")
        XCTAssertFalse(tone.isPlaying)
        XCTAssertEqual(stops, 1, "Stopped once")

        // Once the call's voice is opening, audio coming back doesn't
        // restart it, until the next answered call.
        tone.start()
        tone.voiceOpening()
        tone.start()
        XCTAssertFalse(tone.isPlaying, "No tone into a voice that's opening")
        XCTAssertEqual(plays, 2)
        tone.beginCall()
        tone.start()
        XCTAssertTrue(tone.isPlaying, "The next call's tone plays")
        tone.stop("call ended")

        let silent = HermesCallConnectingTone(player: { nil })
        silent.start()
        XCTAssertFalse(silent.isPlaying, "A tone that couldn't play isn't playing")

        // A two-second cycle, quiet most of it, so it reads as "connecting".
        let cycle = HermesCallConnectingTone.notes.reduce(0) { $0 + $1.1 }
        XCTAssertEqual(cycle, 2, accuracy: 0.001)
        let sounding = HermesCallConnectingTone.notes.filter { $0.0 > 0 }.reduce(0) { $0 + $1.1 }
        XCTAssertLessThan(sounding, 0.5)
        XCTAssertNoThrow(try AVAudioPlayer(data: SynthesizedTone.wav(notes: HermesCallConnectingTone.notes)))
    }

    func testAHangUpSaysWhetherTheCallsVoiceHadStarted() {
        XCTAssertEqual(HermesNativeCalls.hangUpNote(voiceStarted: true), "Hung up")
        XCTAssertEqual(HermesNativeCalls.hangUpNote(voiceStarted: false), "Hung up before the call's voice started")
    }

    func testCallAudioRestartsTheToneOnlyWhileAnAnsweredCallOpens() {
        XCTAssertTrue(HermesNativeCalls.audioRestartsConnectingTone(answered: true, voiceStarted: false),
                      "Audio late or back while the call opens: the tone resumes")
        XCTAssertFalse(HermesNativeCalls.audioRestartsConnectingTone(answered: true, voiceStarted: true), "Its voice runs")
        XCTAssertFalse(HermesNativeCalls.audioRestartsConnectingTone(answered: false, voiceStarted: false), "Still ringing")
    }

    func testTheCallTraceNamesTheVolumeAndMode() {
        XCTAssertEqual(HermesCallAudioRoute.percent(0), "0%")
        XCTAssertEqual(HermesCallAudioRoute.percent(0.4375), "44%")
        XCTAssertEqual(HermesCallAudioRoute.percent(1), "100%")
        XCTAssertEqual(HermesCallAudioRoute.percent(1.2), "100%")
        XCTAssertEqual(HermesCallAudioRoute.describe(AVAudioSession.Mode.voiceChat), "voice chat")
        XCTAssertEqual(HermesCallAudioRoute.describe(AVAudioSession.Mode.default), "default mode")
    }

    func testAnotherCallKeepsACallFromAnsweringByItself() {
        let id = UUID()
        XCTAssertFalse(HermesNativeCalls.otherCallBlocksAutoAnswer(id, calls: [(uuid: id, hasEnded: false)]), "Its own call doesn't count")
        XCTAssertFalse(HermesNativeCalls.otherCallBlocksAutoAnswer(id, calls: [(uuid: id, hasEnded: false), (uuid: UUID(), hasEnded: true)]), "An ended call doesn't either")
        XCTAssertTrue(HermesNativeCalls.otherCallBlocksAutoAnswer(id, calls: [(uuid: id, hasEnded: false), (uuid: UUID(), hasEnded: false)]), "A cellular call would go on hold")
    }

    func testARingAnswersByItselfOnlyWhileItStillWaits() {
        XCTAssertTrue(HermesNativeCalls.ringStillWaitsForAnAnswer(answered: false), "Still ringing")
        XCTAssertFalse(HermesNativeCalls.ringStillWaitsForAnAnswer(answered: true), "Answered by a tap first: a second answer would fail")
        XCTAssertFalse(HermesNativeCalls.ringStillWaitsForAnAnswer(answered: nil), "Declined or ended: its call is gone")
    }

    func testVoiceInUseKeepsACallFromAnsweringByItself() {
        XCTAssertNil(HermesNativeCalls.voiceBlocksAutoAnswer(voiceInUse: false, watchCall: false))
        XCTAssertEqual(HermesNativeCalls.voiceBlocksAutoAnswer(voiceInUse: true, watchCall: false), "voice is in use", "The answer would end at once as Hermes wants to talk")
        XCTAssertEqual(HermesNativeCalls.voiceBlocksAutoAnswer(voiceInUse: false, watchCall: true), "a Watch call is on", "The trace says which")
    }

    func testASiriCallEndsOnlyTheVoiceItOpened() {
        let open = UUID()
        XCTAssertTrue(HermesNativeCalls.openStillOwnsVoice(open, current: open), "Hung up while it opened: its voice goes too")
        XCTAssertFalse(HermesNativeCalls.openStillOwnsVoice(open, current: nil), "Voice started another way since cleared the fence")
        XCTAssertFalse(HermesNativeCalls.openStillOwnsVoice(open, current: UUID()), "Another call's open owns it now")
    }

    /// Issue 4067: iOS takes an outgoing call only from an app on screen,
    /// so one it refuses rings the iPhone as a call from the bot instead.
    func testARefusedSiriCallRingsTheIPhoneInstead() {
        XCTAssertTrue(HermesNativeCalls.ringsBack(after: .invalidAction), "What iOS answers from the background or a locked iPhone")
        XCTAssertTrue(HermesNativeCalls.ringsBack(after: .unentitled))
        XCTAssertTrue(HermesNativeCalls.ringsBack(after: nil), "An answer CallKit didn't name still gets its ring")
        XCTAssertFalse(HermesNativeCalls.ringsBack(after: .maximumCallGroupsReached), "Another call is on: a ring would be refused too, or hold it")
        XCTAssertFalse(HermesNativeCalls.ringsBack(after: .callUUIDAlreadyExists))
        XCTAssertTrue(HermesNativeCalls.comesForwardFirst(unlocked: true, onScreen: false), "Unlocked, Conduit comes forward and the call starts with no tap")
        XCTAssertFalse(HermesNativeCalls.comesForwardFirst(unlocked: false, onScreen: false), "Locked, coming forward would ask for the unlock the ring spares")
        XCTAssertFalse(HermesNativeCalls.comesForwardFirst(unlocked: true, onScreen: true), "On screen already: the refusal has another cause")
    }

    func testAPushDuringASiriCallKeepsThatCallsTrace() {
        XCTAssertTrue(HermesNativeCalls.pushStartsTrace(.ring, liveCalls: 0, siriCalls: 0))
        XCTAssertFalse(HermesNativeCalls.pushStartsTrace(.ring, liveCalls: 0, siriCalls: 1), "A Siri call on keeps its trace")
        XCTAssertFalse(HermesNativeCalls.pushStartsTrace(.ring, liveCalls: 1, siriCalls: 0), "A live call keeps its trace")
        XCTAssertFalse(HermesNativeCalls.pushStartsTrace(.endAtOnce(.none), liveCalls: 0, siriCalls: 0))
    }

    func testARecentsCallFindsItsBot() {
        let bots = ["default", "Furina", "nova.dev"]
        XCTAssertEqual(HermesNativeCalls.profile(calling: "hermes+furina@hermesconduit.app", among: bots), "Furina", "The address folds case: matched to the bot, not read back")
        XCTAssertEqual(HermesNativeCalls.profile(calling: " HERMES+default@hermesconduit.app ", among: bots), "default")
        XCTAssertEqual(HermesNativeCalls.profile(calling: "hermes+nova.dev@hermesconduit.app", among: bots), "nova.dev")
        XCTAssertNil(HermesNativeCalls.profile(calling: "hermes@hermesconduit.app", among: bots), "A call naming no bot")
        XCTAssertNil(HermesNativeCalls.profile(calling: "hermes+atlas@hermesconduit.app", among: bots), "A bot not on this dashboard")
        XCTAssertNil(HermesNativeCalls.profile(calling: "furina@example.com", among: bots))
    }
}
