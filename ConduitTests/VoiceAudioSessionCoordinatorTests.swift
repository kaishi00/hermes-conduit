//
//  VoiceAudioSessionCoordinatorTests.swift
//  ConduitTests
//
//  Deterministic ownership semantics for the audio-session coordinator.
//  These run against a mocked session seam — never the process-global
//  AVAudioSession — so they assert exactly which policy won, how often the
//  session was (de)activated, and that cleanup is idempotent.
//

import AVFAudio
import os
import XCTest
@testable import Conduit

@MainActor
final class VoiceAudioSessionCoordinatorTests: XCTestCase {
    private var session: MockVoiceAudioSession!
    private var coordinator: VoiceAudioSessionCoordinator!

    override func setUp() {
        super.setUp()
        session = MockVoiceAudioSession()
        coordinator = VoiceAudioSessionCoordinator(session: session)
    }

    func testConversationCaptureActivatesConversationPolicy() throws {
        let lease = try coordinator.acquire(.conversationCapture)

        XCTAssertEqual(session.categoryCalls.count, 1)
        XCTAssertEqual(session.categoryCalls.last?.category, .playAndRecord)
        XCTAssertEqual(session.categoryCalls.last?.mode, .voiceChat)
        XCTAssertTrue(session.categoryCalls.last?.options.contains(.allowBluetoothHFP) ?? false)
        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
        XCTAssertEqual(session.activationCount, 1)
        _ = lease
    }

    func testConversationPlaybackJoinsCaptureWithoutReconfiguring() throws {
        _ = try coordinator.acquire(.conversationCapture)
        session.resetRecordings()

        _ = try coordinator.acquire(.conversationPlayback)

        XCTAssertEqual(session.categoryCalls.count, 0, "conversation playback must join the capture-owned session")
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
    }

    func testPlaybackReleaseKeepsCaptureOwnedSessionActive() throws {
        let captureLease = try coordinator.acquire(.conversationCapture)
        let playbackLease = try coordinator.acquire(.conversationPlayback)

        coordinator.release(playbackLease)

        XCTAssertEqual(session.deactivationCount, 0, "playback release must not deactivate while capture owns the session")
        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
        _ = captureLease
    }

    func testLastConversationOwnerDeactivatesWithNotifyOthers() throws {
        let captureLease = try coordinator.acquire(.conversationCapture)
        let playbackLease = try coordinator.acquire(.conversationPlayback)

        coordinator.release(playbackLease)
        coordinator.release(captureLease)

        XCTAssertEqual(session.deactivationCount, 1, "the session deactivates exactly once when the last owner releases")
        XCTAssertEqual(session.lastDeactivationOptions, .notifyOthersOnDeactivation)
        XCTAssertNil(coordinator.appliedPolicy)
    }

    func testConversationPlaybackWithoutCaptureKeepsConversationPolicy() throws {
        // A voice conversation whose microphone is paused can still be
        // speaking: the route must not churn mid-playback, so conversation
        // playback alone keeps the conversation policy.
        _ = try coordinator.acquire(.conversationPlayback)

        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
        XCTAssertEqual(session.categoryCalls.last?.category, .playAndRecord)
    }

    func testStandalonePlaybackUsesOutputOnlyPolicy() throws {
        _ = try coordinator.acquire(.standalonePlayback)

        XCTAssertEqual(session.categoryCalls.last?.category, .playback)
        XCTAssertTrue(session.categoryCalls.last?.options.contains(.mixWithOthers) ?? false)
        XCTAssertTrue(session.categoryCalls.last?.options.contains(.duckOthers) ?? false)
        XCTAssertEqual(session.categoryCalls.last?.mode, .default)
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)
        XCTAssertEqual(session.activationCount, 1)
    }

    func testStandalonePlaybackWithNothingElsePlayingOwnsTheSession() throws {
        // #373: with no other media to duck, Read Aloud takes a non-mixable
        // session so iOS routes Now Playing controls to it.
        session.isOtherAudioPlaying = false
        _ = try coordinator.acquire(.standalonePlayback)

        XCTAssertEqual(session.categoryCalls.last?.category, .playback)
        XCTAssertEqual(session.categoryCalls.last?.options, [])
        XCTAssertEqual(session.categoryCalls.last?.mode, .spokenAudio)
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)
        XCTAssertEqual(session.activationCount, 1)
    }

    func testCardMediaPausesOtherMediaAndHandsItBack() throws {
        // A card's audio or video plays like a player: not mixable, so
        // music pauses, and its end resumes it (issue 826).
        let lease = try coordinator.acquire(.mediaPlayback)

        XCTAssertEqual(session.categoryCalls.last?.category, .playback)
        XCTAssertEqual(session.categoryCalls.last?.mode, .default)
        XCTAssertEqual(session.categoryCalls.last?.options, [])
        XCTAssertEqual(coordinator.appliedPolicy, .mediaPlayback)

        coordinator.release(lease)
        XCTAssertEqual(session.lastDeactivationOptions, .notifyOthersOnDeactivation)
        XCTAssertNil(coordinator.appliedPolicy)
    }

    func testCardMediaPlaysWithinAConversationAndReadAloud() throws {
        let conversation = try coordinator.acquire(.conversationCapture)
        let readAloud = try coordinator.acquire(.standalonePlayback)
        session.resetRecordings()

        let card = try coordinator.acquire(.mediaPlayback)
        XCTAssertEqual(session.categoryCalls.count, 0, "a card never reconfigures a session someone else holds")
        coordinator.release(conversation)
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)
        session.resetRecordings()

        coordinator.release(readAloud)
        XCTAssertEqual(coordinator.appliedPolicy, .mediaPlayback, "the card still playing keeps the session")
        XCTAssertEqual(session.deactivationCount, 0)
        coordinator.release(card)
        XCTAssertEqual(session.deactivationCount, 1)
    }

    func testCardMediaInACallFromHermesLeavesCallKitsSession() throws {
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        session.resetRecordings()

        let card = try coordinator.acquire(.mediaPlayback)
        coordinator.release(card)

        XCTAssertEqual(session.categoryCalls.count, 0)
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertEqual(session.deactivationCount, 0)
    }

    func testCardMediaGivesWayToTheMicrophone() async throws {
        var stopped = 0
        let card = try coordinator.acquire(.mediaPlayback) { stopped += 1 }

        let dictation = try coordinator.acquire(.conversationCapture)
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(stopped, 1)
        coordinator.release(card)
        coordinator.release(dictation)
    }

    func testStandalonePlaybackCannotDowngradeActiveConversation() throws {
        _ = try coordinator.acquire(.conversationCapture)
        session.resetRecordings()

        _ = try coordinator.acquire(.standalonePlayback)

        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
        XCTAssertEqual(session.categoryCalls.count, 0, "standalone playback must not reconfigure an active conversation session")
        XCTAssertEqual(session.deactivationCount, 0)
    }

    func testReleasingConversationOwnerHandsOffToStandaloneWithoutDeactivation() throws {
        // Read aloud cannot start mid-conversation today (AppState mutual
        // exclusion), but if a standalone lease ever overlaps a conversation
        // lease, the handoff must transition policies without an
        // intermediate deactivation.
        let captureLease = try coordinator.acquire(.conversationCapture)
        _ = try coordinator.acquire(.standalonePlayback)
        session.resetRecordings()

        coordinator.release(captureLease)

        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)
        XCTAssertEqual(session.deactivationCount, 0)
        XCTAssertEqual(session.categoryCalls.last?.category, .playback)
    }

    func testAcquiringConversationUnderStandaloneUpgradesWithoutDeactivation() throws {
        _ = try coordinator.acquire(.standalonePlayback)
        session.resetRecordings()

        _ = try coordinator.acquire(.conversationCapture)

        XCTAssertEqual(session.deactivationCount, 0)
        XCTAssertEqual(session.categoryCalls.last?.category, .playAndRecord)
        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
    }

    func testReassertFailureKeepsPolicySoLaterReleaseStillDeactivates() throws {
        let lease = try coordinator.acquire(.conversationCapture)
        session.categoryError = VoiceAudioSessionMockError.configurationFailed

        XCTAssertThrowsError(try coordinator.reassert())
        XCTAssertEqual(coordinator.appliedPolicy, .conversation, "a failed reassert keeps the last known-applied policy")
        session.resetRecordings()

        // With the last owner gone, the retained policy must still diff
        // against the inactive target so the final deactivation runs — the
        // exact sequence a failed route-change restart produces.
        coordinator.release(lease)

        XCTAssertEqual(session.deactivationCount, 1)
        XCTAssertNil(coordinator.appliedPolicy)
    }

    func testStandaloneReleaseDeactivatesImmediately() throws {
        let lease = try coordinator.acquire(.standalonePlayback)

        coordinator.release(lease)

        XCTAssertEqual(session.deactivationCount, 1)
        XCTAssertEqual(session.lastDeactivationOptions, .notifyOthersOnDeactivation)
        XCTAssertNil(coordinator.appliedPolicy)
    }

    func testSequentialPolicySwitchDeactivatesThenReactivatesStandalone() throws {
        let conversationLease = try coordinator.acquire(.conversationPlayback)
        coordinator.release(conversationLease)
        XCTAssertEqual(session.deactivationCount, 1, "the all-owners-gone transition deactivates before the next policy")
        session.resetRecordings()

        _ = try coordinator.acquire(.standalonePlayback)

        XCTAssertEqual(session.categoryCalls.last?.category, .playback)
        XCTAssertEqual(session.activationCount, 1)
    }

    func testReleaseIsIdempotentAndCannotUnderflow() throws {
        let lease = try coordinator.acquire(.standalonePlayback)
        coordinator.release(lease)
        session.resetRecordings()

        coordinator.release(lease)

        XCTAssertEqual(session.deactivationCount, 0, "releasing an already-released lease must be a no-op")
        XCTAssertNil(coordinator.appliedPolicy)
    }

    func testUnknownLeaseReleaseIsNoOp() {
        coordinator.release(VoiceAudioLease(id: UUID()))

        XCTAssertEqual(session.deactivationCount, 0)
    }

    func testAcquireFailureDoesNotLeakOwnership() throws {
        session.categoryError = VoiceAudioSessionMockError.configurationFailed

        XCTAssertThrowsError(try coordinator.acquire(.conversationCapture))
        XCTAssertNil(coordinator.appliedPolicy)

        session.categoryError = nil
        let lease = try coordinator.acquire(.conversationCapture)

        XCTAssertEqual(session.activationCount, 1)
        coordinator.release(lease)
        XCTAssertEqual(session.deactivationCount, 1)
    }

    func testReleaseAfterAcquireDeactivatesAndIsRepeatable() throws {
        let lease = try coordinator.acquire(.standalonePlayback)
        coordinator.release(lease)

        XCTAssertNil(coordinator.appliedPolicy)
        XCTAssertEqual(session.deactivationCount, 1)

        let second = try coordinator.acquire(.standalonePlayback)
        _ = second
        XCTAssertEqual(session.activationCount, 2)
    }

    func testActivationFailureAfterCategorySucceedsDoesNotLeakOwnership() throws {
        session.activateError = VoiceAudioSessionMockError.activationFailed

        XCTAssertThrowsError(try coordinator.acquire(.conversationCapture))
        XCTAssertNil(coordinator.appliedPolicy, "a failed activation must not mark the policy applied")

        session.activateError = nil
        let lease = try coordinator.acquire(.conversationCapture)

        XCTAssertEqual(session.categoryCalls.count, 2, "the retry must re-run configuration")
        XCTAssertEqual(session.activationCount, 1)
        coordinator.release(lease)
        XCTAssertEqual(session.deactivationCount, 1)
    }

    func testDeactivationFailureDoesNotCrashAndIsRetriedOnNextTransition() throws {
        let lease = try coordinator.acquire(.standalonePlayback)
        session.deactivateError = VoiceAudioSessionMockError.deactivationFailed

        coordinator.release(lease)

        // The failed deactivation must not crash or misreport the session as
        // inactive while the system session is actually still applied. The
        // mock records only successful calls, so zero recorded deactivations
        // plus a retained policy means the attempt threw and was swallowed.
        XCTAssertEqual(session.deactivationCount, 0)
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)

        // The next ownership transition retries the deactivation instead of
        // assuming the session went inactive.
        session.deactivateError = nil
        let retryLease = try coordinator.acquire(.standalonePlayback)
        coordinator.release(retryLease)

        XCTAssertEqual(session.deactivationCount, 1)
        XCTAssertEqual(session.lastDeactivationOptions, .notifyOthersOnDeactivation)
        XCTAssertNil(coordinator.appliedPolicy)
    }

    func testReassertReappliesPolicyForLiveOwners() throws {
        _ = try coordinator.acquire(.conversationCapture)
        session.resetRecordings()

        try coordinator.reassert()

        XCTAssertEqual(session.categoryCalls.count, 1, "reassert must reconfigure a live owner's session")
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
    }

    func testFailedStandaloneToConversationAcquisitionRollsBackAndRestoresPolicy() throws {
        _ = try coordinator.acquire(.standalonePlayback)
        session.resetRecordings()

        // One-shot activation failure: the transition switches the category
        // to conversation, then cannot activate.
        session.pendingActivationFailures = 1
        XCTAssertThrowsError(try coordinator.acquire(.conversationCapture))

        // The rolled-back acquisition must not leave the physical session
        // partially switched under the surviving standalone owner: the
        // compensating transition re-applied the standalone policy in full
        // (category restored, activation retried successfully).
        XCTAssertEqual(session.categoryCalls.map(\.category), [.playAndRecord, .playback])
        XCTAssertEqual(session.activationCount, 1, "the rollback re-activated the remaining policy")
        XCTAssertEqual(session.deactivationCount, 0)
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)

        // The failed lease was removed: an acquire matching the applied
        // policy is a plain ownership no-op with no reconfiguration.
        session.resetRecordings()
        _ = try coordinator.acquire(.standalonePlayback)
        XCTAssertEqual(session.categoryCalls.count, 0)
        XCTAssertEqual(session.activationCount, 0)
    }

    func testFailedAcquisitionWithStickyFailureStaysRecoverable() throws {
        _ = try coordinator.acquire(.standalonePlayback)
        session.resetRecordings()

        // Sticky failure: both the conversation transition and the rollback
        // fail. The coordinator must keep the bookkeeping consistent with
        // the surviving owner and keep demanding a full re-apply.
        session.activateError = VoiceAudioSessionMockError.activationFailed
        XCTAssertThrowsError(try coordinator.acquire(.conversationCapture))

        XCTAssertEqual(session.categoryCalls.count, 2, "the transition and the rollback each attempted the category")
        XCTAssertEqual(session.activationCount, 0, "neither the transition nor the rollback activated")
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)

        // Once activations succeed again, the very next ownership transition
        // — even one matching the applied policy — re-applies the full
        // configuration instead of trusting the stale bookkeeping.
        session.activateError = nil
        session.resetRecordings()
        _ = try coordinator.acquire(.standalonePlayback)
        XCTAssertEqual(session.categoryCalls.count, 1)
        XCTAssertEqual(session.activationCount, 1)
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)
    }

    func testFailedConversationToStandaloneHandoffWithExistingOwnersRecovers() throws {
        let captureLease = try coordinator.acquire(.conversationCapture)
        _ = try coordinator.acquire(.standalonePlayback)
        session.resetRecordings()

        // Releasing capture hands ownership to the surviving standalone
        // owner: the category switches to .playback, then a one-shot
        // activation failure hits.
        session.pendingActivationFailures = 1
        coordinator.release(captureLease)

        // The release path immediately re-applied the remaining standalone
        // policy in full, so bookkeeping and physical session agree again.
        XCTAssertEqual(session.categoryCalls.map(\.category), [.playback, .playback])
        XCTAssertEqual(session.activationCount, 1, "the release path restored the remaining standalone policy")
        XCTAssertEqual(session.deactivationCount, 0, "a failed handoff must not deactivate the session")
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)

        // Ownership is now cleanly standalone: acquiring conversation
        // capture performs a normal policy transition.
        session.resetRecordings()
        _ = try coordinator.acquire(.conversationCapture)
        XCTAssertEqual(session.categoryCalls.count, 1)
        XCTAssertEqual(session.categoryCalls.last?.category, .playAndRecord)
        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
    }

    func testReassertWithoutOwnersDoesNothing() throws {
        try coordinator.reassert()

        XCTAssertEqual(session.categoryCalls.count, 0)
        XCTAssertEqual(session.activationCount, 0)
    }

    /// Service-level ownership check that needs no audio hardware: encoded
    /// playback acquires a lease before constructing the player, so a startup
    /// failure (here: invalid audio data) must roll the lease back through
    /// the coordinator — the same acquire/rollback contract the engine paths
    /// rely on. Engine-dependent paths (natural PCM completion, interruption,
    /// configuration change) remain manual/device verification.
    func testEncodedPlaybackStartupFailureReleasesAcquiredLease() async throws {
        let service = AVSpeechPlaybackService(coordinator: coordinator)

        do {
            try await service.playEncodedAudioData(Data())
            XCTFail("Expected invalid audio data to throw")
        } catch {}

        XCTAssertEqual(session.categoryCalls.count, 1, "ownership was acquired before the player was built")
        XCTAssertEqual(session.categoryCalls.last?.category, .playback)
        XCTAssertEqual(session.deactivationCount, 1, "the failure must release the acquired lease")
        XCTAssertNil(coordinator.appliedPolicy)
    }

    func testEncodedOggVorbisThrowsAndReleasesAcquiredLease() async throws {
        let service = AVSpeechPlaybackService(coordinator: coordinator)
        var vorbisBOS = Data("OggS".utf8)
        vorbisBOS.append(0) // version
        vorbisBOS.append(0x02) // BOS
        vorbisBOS.append(contentsOf: [UInt8](repeating: 0, count: 20)) // granule + serial + seq + crc
        let payload = Data([0x01]) + Data("vorbis".utf8) + Data(repeating: 0, count: 23)
        vorbisBOS.append(1) // 1 segment
        vorbisBOS.append(UInt8(payload.count))
        vorbisBOS.append(payload)

        do {
            try await service.playEncodedAudioData(vorbisBOS)
            XCTFail("Expected unsupported Ogg Vorbis stream to throw")
        } catch {}

        XCTAssertEqual(session.categoryCalls.count, 1)
        XCTAssertEqual(session.deactivationCount, 1)
        XCTAssertNil(coordinator.appliedPolicy)
        XCTAssertFalse(service.isPlaying)
    }

    func testEncodedPlaybackAbortsWhenCancelledDuringDetachedRemux() async throws {
        let service = AVSpeechPlaybackService(coordinator: coordinator)
        var ogg = Data("OggS".utf8)
        ogg.append(0)
        ogg.append(0x02)
        ogg.append(contentsOf: [UInt8](repeating: 0, count: 20))
        ogg.append(1)
        ogg.append(30)
        ogg.append(Data([0x01]) + Data("vorbis".utf8) + Data(repeating: 0, count: 23))

        let task = Task { @MainActor in
            try await service.playEncodedAudioData(ogg)
        }
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected cancelled encoded playback to throw")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertTrue(session.categoryCalls.isEmpty, "cancelled detached remux must not acquire session lease")
        XCTAssertNil(coordinator.appliedPolicy)
        XCTAssertFalse(service.isPlaying)
    }

    // MARK: Interruptions (issue 826)

    /// Systems before 27 post interruptionNotification; every observer
    /// reads it as one shape, the system's advice to resume included.
    func testLegacyInterruptionNotificationsReadAsOneShape() {
        func legacy(_ userInfo: [AnyHashable: Any]) -> AudioSessionInterruption? {
            AudioSessionInterruption.legacy(Notification(name: AVAudioSession.interruptionNotification, object: nil, userInfo: userInfo))
        }
        let began = AVAudioSession.InterruptionType.began.rawValue
        let ended = AVAudioSession.InterruptionType.ended.rawValue
        let resume = AVAudioSession.InterruptionOptions.shouldResume.rawValue
        XCTAssertEqual(legacy([AVAudioSessionInterruptionTypeKey: began]), .began)
        XCTAssertEqual(legacy([AVAudioSessionInterruptionTypeKey: ended, AVAudioSessionInterruptionOptionKey: resume]), .ended(shouldResume: true))
        XCTAssertEqual(legacy([AVAudioSessionInterruptionTypeKey: ended]), .ended(shouldResume: false))
        XCTAssertNil(legacy([:]))
    }

    /// The ringtone a pick previews in Settings > Calls from Hermes (issue
    /// 2445) holds the audio session only while it plays: an interruption
    /// beginning ends it, one ending alone doesn't.
    func testARingtonePreviewGivesUpTheSessionWhenInterrupted() async throws {
        let center = NotificationCenter()
        let preview = HermesRingtonePreview(coordinator: coordinator, center: center, isPhoneCallInProgress: { false })
        preview.play(.chime, voiceInUse: false)
        guard preview.isPlaying else { throw XCTSkip("no audio output to play the tone on") }
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)

        AudioSessionInterruption.ended(shouldResume: true).post(on: center)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(preview.isPlaying, "an interruption ending is not one beginning")
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)

        AudioSessionInterruption.began.post(on: center)
        for _ in 0..<200 where preview.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(preview.isPlaying)
        XCTAssertNil(coordinator.appliedPolicy, "the preview's lease is released")

        preview.stop()
        XCTAssertEqual(session.deactivationCount, 1, "stopping twice releases once")
    }

    /// Nothing plays, and the session isn't taken, over voice or over a
    /// phone call of any app's.
    func testARingtonePreviewStaysQuietOverACall() {
        var onCall = true
        let preview = HermesRingtonePreview(coordinator: coordinator, center: NotificationCenter(), isPhoneCallInProgress: { onCall })
        preview.play(.chime, voiceInUse: false)
        XCTAssertFalse(preview.isPlaying)
        onCall = false
        preview.play(.chime, voiceInUse: true)
        XCTAssertFalse(preview.isPlaying)
        preview.play(.system, voiceInUse: false)
        XCTAssertFalse(preview.isPlaying, "iOS's own ringtone isn't Conduit's to play")
        XCTAssertEqual(session.activationCount, 0)
        XCTAssertNil(coordinator.appliedPolicy)
    }

    /// What the forwarder posts is what observers read back.
    func testAnInterruptionReadsBackFromItsNotification() {
        let center = NotificationCenter()
        let read = OSAllocatedUnfairLock<[AudioSessionInterruption?]>(initialState: [])
        let observer = center.addObserver(forName: .audioSessionInterruption, object: nil, queue: nil) { note in
            read.withLock { $0.append(AudioSessionInterruption(note)) }
        }
        defer { center.removeObserver(observer) }
        AudioSessionInterruption.began.post(on: center)
        AudioSessionInterruption.ended(shouldResume: false).post(on: center)
        XCTAssertEqual(read.withLock { $0 }, [.began, .ended(shouldResume: false)])
        XCTAssertNil(AudioSessionInterruption(Notification(name: .audioSessionInterruption)))
    }

    /// iOS 27's notifications without their contexts say nothing, so the
    /// forwarder posts nothing: not "ended, don't resume", which would
    /// leave paused observers parked, and not "began" for an inactive
    /// session it can't attribute to the system.
    func testIOS27NotificationsWithoutTheirContextsForwardNothing() throws {
        guard #available(iOS 27, *) else { throw XCTSkip("the iOS 27 notifications need iOS 27") }
        let center = NotificationCenter.default
        let read = OSAllocatedUnfairLock<[AudioSessionInterruption?]>(initialState: [])
        let observer = center.addObserver(forName: .audioSessionInterruption, object: nil, queue: nil) { note in
            read.withLock { $0.append(AudioSessionInterruption(note)) }
        }
        defer { center.removeObserver(observer) }
        center.post(name: AVAudioSession.resumptionRecommendationNotification, object: nil)
        center.post(name: AVAudioSession.didBecomeInactiveNotification, object: nil)
        XCTAssertEqual(read.withLock { $0 }, [])
        // The forwarder is listening: what it reposts arrives here.
        AudioSessionInterruption.began.post()
        XCTAssertEqual(read.withLock { $0 }, [.began])
    }
}

@MainActor
extension VoiceAudioSessionCoordinatorTests {
    func testWakeListeningMixesWithOtherAudio() throws {
        _ = try coordinator.acquire(.wakeListening)

        XCTAssertEqual(coordinator.appliedPolicy, .wakeListening)
        XCTAssertEqual(session.categoryCalls.last?.category, .playAndRecord)
        XCTAssertEqual(session.categoryCalls.last?.mode, .default)
        XCTAssertTrue(session.categoryCalls.last?.options.contains(.mixWithOthers) ?? false)
        XCTAssertTrue(
            session.categoryCalls.last?.options.contains(.defaultToSpeaker) ?? false,
            "without headphones, other apps' audio stays on the loudspeaker, not the earpiece"
        )
        XCTAssertFalse(session.categoryCalls.last?.options.contains(.allowBluetoothHFP) ?? true)
        XCTAssertFalse(coordinator.hasOwnersOtherThanWakeListening)
    }

    /// Notifier issue 1349: opening Conduit stopped music playing to a
    /// Wi-Fi speaker. A record category drops the AirPlay route unless it
    /// is allowed, as it drops A2DP headphones.
    func testWakeListeningKeepsAirPlayAndBluetoothOutputs() throws {
        _ = try coordinator.acquire(.wakeListening)

        let options = try XCTUnwrap(session.categoryCalls.last?.options)
        XCTAssertTrue(options.contains(.allowAirPlay), "music on a Wi-Fi speaker keeps its route")
        XCTAssertTrue(options.contains(.allowBluetoothA2DP), "music on Bluetooth headphones keeps its route")
    }

    /// Wake is the only owner nobody starts by hand: once it lets go the
    /// session is handed back, so other apps' audio is told it can resume.
    func testWakeListeningHandsTheSessionBackWhenItStops() throws {
        let wake = try coordinator.acquire(.wakeListening)
        coordinator.release(wake)

        XCTAssertNil(coordinator.appliedPolicy)
        XCTAssertEqual(session.activationCalls.last?.active, false)
        XCTAssertEqual(session.activationCalls.last?.options, .notifyOthersOnDeactivation)
    }

    func testAnyOtherOwnerOutranksWakeListening() throws {
        _ = try coordinator.acquire(.wakeListening)
        let playback = try coordinator.acquire(.standalonePlayback)
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)
        XCTAssertTrue(coordinator.hasOwnersOtherThanWakeListening)

        let capture = try coordinator.acquire(.conversationCapture)
        XCTAssertEqual(coordinator.appliedPolicy, .conversation)

        coordinator.release(capture)
        coordinator.release(playback)
        XCTAssertEqual(coordinator.appliedPolicy, .wakeListening)
        XCTAssertFalse(coordinator.hasOwnersOtherThanWakeListening)
    }

    func testAnotherCaptureOwnerTakesOverAGivingWayOwner() async throws {
        var takenOver = 0
        let dictation = try coordinator.acquire(.conversationCapture) { takenOver += 1 }
        XCTAssertTrue(coordinator.hasCaptureOwner)

        let playback = try coordinator.acquire(.standalonePlayback)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(takenOver, 0, "only capture takes over")

        let voice = try coordinator.acquire(.conversationCapture)
        XCTAssertEqual(takenOver, 0, "the handler must not re-enter the coordinator mid-transition")
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(takenOver, 1)

        coordinator.release(dictation)
        coordinator.release(voice)
        coordinator.release(playback)
        XCTAssertFalse(coordinator.hasCaptureOwner)
        _ = try coordinator.acquire(.conversationCapture)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(takenOver, 1, "a released owner is never called")
    }

    func testWakeListeningYieldsBeforeAnotherOwnerAcquires() throws {
        var wake: VoiceAudioLease? = try coordinator.acquire(.wakeListening)
        var yields = 0
        coordinator.onWakeListenerMustYield = { [weak self] in
            yields += 1
            // The listener lets go inside the call, as AppState's does.
            if let self, let lease = wake { self.coordinator.release(lease) }
            wake = nil
        }

        let dictation = try coordinator.acquire(.conversationCapture)
        XCTAssertEqual(yields, 1, "the listener stops before the new owner's microphone starts (#333)")
        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
        XCTAssertTrue(coordinator.hasCaptureOwner)

        coordinator.release(dictation)
        XCTAssertNil(coordinator.appliedPolicy)
        _ = try coordinator.acquire(.wakeListening)
        _ = try coordinator.acquire(.wakeListening)
        XCTAssertEqual(yields, 1, "wake listening never yields to itself")
    }

    func testOwnerChangesNotifyOnALaterTurn() async throws {
        var notifications = 0
        coordinator.onOwnersChanged = { notifications += 1 }

        let lease = try coordinator.acquire(.standalonePlayback)
        XCTAssertEqual(notifications, 0, "the callback must not re-enter the coordinator mid-transition")
        await Task.yield()
        await Task.yield()
        XCTAssertGreaterThanOrEqual(notifications, 1)

        coordinator.release(lease)
        await Task.yield()
        await Task.yield()
        XCTAssertGreaterThanOrEqual(notifications, 2)
    }

    // MARK: Calls from Hermes in CallKit

    func testNativeCallDropsDefaultToSpeakerSoTheSpeakerButtonCanTurnItOff() throws {
        coordinator.configureForIncomingCall()
        _ = try coordinator.acquire(.conversationCapture)

        XCTAssertFalse(session.categoryCalls.contains { $0.options.contains(.defaultToSpeaker) },
                       "with .defaultToSpeaker a cleared override still plays on the loudspeaker")
        XCTAssertTrue(session.categoryCalls.last?.options.contains(.allowBluetoothHFP) ?? false)
        XCTAssertEqual(session.categoryCalls.last?.mode, .voiceChat)
    }

    /// CallKit's Speaker button never learns of a move Conduit makes: a
    /// call Conduit put on the loudspeaker showed the button off.
    func testNativeCallStartsOnTheEarpieceForTheSpeakerButton() throws {
        // A conversation before the call had moved to the loudspeaker.
        try session.overrideOutputToSpeaker()
        session.resetRecordings()
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        _ = try coordinator.acquire(.conversationCapture)
        _ = try coordinator.acquire(.conversationPlayback)

        XCTAssertEqual(session.speakerOverrides, 0)
        XCTAssertTrue(session.isOutputOnBuiltInReceiver)
    }

    /// The reply's player raises speech only on the loudspeaker, in a
    /// call from Hermes or a call in the app.
    func testConversationSpeechOnTheSpeakerIsToldApart() throws {
        coordinator = VoiceAudioSessionCoordinator(session: session, hasEarpiece: true)
        XCTAssertFalse(coordinator.conversationPlaysOnBuiltInSpeaker, "nothing holds the session")

        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        _ = try coordinator.acquire(.conversationCapture)
        XCTAssertFalse(coordinator.conversationPlaysOnBuiltInSpeaker, "the call starts on the earpiece")

        coordinator.setNativeCallSpeaker(true)
        XCTAssertTrue(coordinator.conversationPlaysOnBuiltInSpeaker)

        coordinator.setNativeCallSpeaker(false)
        XCTAssertFalse(coordinator.conversationPlaysOnBuiltInSpeaker)
    }

    func testReadAloudOnTheSpeakerIsNotConversationSpeech() throws {
        _ = try coordinator.acquire(.standalonePlayback)
        try session.overrideOutputToSpeaker()

        XCTAssertTrue(session.isOutputOnBuiltInSpeaker)
        XCTAssertFalse(coordinator.conversationPlaysOnBuiltInSpeaker)
    }

    // MARK: The call screen's Speaker button

    /// Conduit's call screen covers CallKit's, so an answered call needs
    /// a Speaker button of its own.
    func testCallScreenSpeakerShowsForTheCallOnAnIPhone() {
        coordinator = VoiceAudioSessionCoordinator(session: session, hasEarpiece: true)
        XCTAssertFalse(coordinator.nativeCallSpeaker.isShown)

        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()

        XCTAssertTrue(coordinator.nativeCallSpeaker.isShown)
        XCTAssertFalse(coordinator.nativeCallSpeaker.isOn, "the call starts on the earpiece")

        coordinator.nativeCallEnded()

        XCTAssertFalse(coordinator.nativeCallSpeaker.isShown)
        XCTAssertFalse(coordinator.nativeCallSpeaker.isOn)
    }

    func testCallScreenSpeakerStaysHiddenWithoutAnEarpiece() {
        coordinator = VoiceAudioSessionCoordinator(session: session, hasEarpiece: false)
        coordinator.configureForIncomingCall()

        XCTAssertFalse(coordinator.nativeCallSpeaker.isShown)
    }

    func testCallScreenSpeakerMovesTheCallAndBackWithoutTouchingCallKitsSession() throws {
        coordinator = VoiceAudioSessionCoordinator(session: session, hasEarpiece: true)
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        _ = try coordinator.acquire(.conversationCapture)
        session.resetRecordings()

        coordinator.setNativeCallSpeaker(true)

        XCTAssertEqual(session.speakerOverrides, 1)
        XCTAssertTrue(session.isOutputOnBuiltInSpeaker)
        XCTAssertTrue(coordinator.nativeCallSpeaker.isOn)

        coordinator.setNativeCallSpeaker(false)

        XCTAssertEqual(session.overrideClears, 1)
        XCTAssertTrue(session.isOutputOnBuiltInReceiver)
        XCTAssertFalse(coordinator.nativeCallSpeaker.isOn)
        XCTAssertEqual(session.activationCount, 0, "the session is CallKit's to keep active")
        XCTAssertTrue(session.categoryCalls.isEmpty)
    }

    /// Classic holds nothing between turns, and a reapply may set the
    /// category: the speaker the user picked stays.
    func testCallScreenSpeakerSurvivesTheNextTurn() throws {
        coordinator = VoiceAudioSessionCoordinator(session: session, hasEarpiece: true)
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        let lease = try coordinator.acquire(.conversationCapture)
        coordinator.setNativeCallSpeaker(true)
        coordinator.release(lease)

        _ = try coordinator.acquire(.conversationCapture)
        try coordinator.reassert()

        XCTAssertTrue(session.isOutputOnBuiltInSpeaker)
        XCTAssertEqual(session.deactivationCount, 0)
    }

    /// CallKit's own button, or the Control Center route picker.
    func testCallScreenSpeakerFollowsARouteChangeMadeElsewhere() {
        coordinator = VoiceAudioSessionCoordinator(session: session, hasEarpiece: true)
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()

        session.speakerButtonTurnedOn()
        coordinator.nativeCallRouteChanged()

        XCTAssertTrue(coordinator.nativeCallSpeaker.isOn)
    }

    func testCallScreenSpeakerDoesNothingOutsideACall() {
        coordinator = VoiceAudioSessionCoordinator(session: session, hasEarpiece: true)
        coordinator.setNativeCallSpeaker(true)

        XCTAssertEqual(session.speakerOverrides, 0)
        XCTAssertFalse(coordinator.nativeCallSpeaker.isOn)
    }

    func testReactivatedCallAudioLeavesTheEarpieceTheUserChose() {
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        // The Speaker button turned the speaker off, then an interruption
        // ended and CallKit activated the audio again.
        session.isOutputOnBuiltInSpeaker = false
        session.isOutputOnBuiltInReceiver = true
        session.resetRecordings()

        coordinator.nativeCallAudioActivated()

        XCTAssertEqual(session.speakerOverrides, 0)
    }

    func testCallAnsweredOnHeadphonesStaysOnThem() {
        session.isOutputOnBuiltInReceiver = false
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()

        XCTAssertEqual(session.speakerOverrides, 0, "the override would take the call off the headset")

        // The headphones come off mid-call: iOS's earpiece stands.
        session.isOutputOnBuiltInReceiver = true
        coordinator.nativeCallAudioActivated()

        XCTAssertEqual(session.speakerOverrides, 0)
    }

    func testReapplyInANativeCallKeepsTheSpeakerWhileItIsOn() throws {
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        _ = try coordinator.acquire(.conversationCapture)
        session.speakerButtonTurnedOn()
        session.resetRecordings()

        try coordinator.reassert()

        XCTAssertEqual(session.speakerOverrides, 1, "the category change clears the override: put it back")
    }

    func testReassertAfterTheSpeakerButtonDoesNotLoop() throws {
        session.reportsCurrentCategory = true
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        _ = try coordinator.acquire(.conversationCapture)
        session.speakerButtonTurnedOn()
        let categoryChanges = session.categoryCalls.count
        let overrides = session.speakerOverrides

        // The button's route change reasserts (GPT-Live's link
        // reasserts on every route change but a category change).
        try coordinator.reassert()

        XCTAssertEqual(session.categoryCalls.count, categoryChanges, "the call's category is already in place")
        XCTAssertEqual(session.speakerOverrides, overrides, "no new override, so no new route change to loop on")
        XCTAssertEqual(session.activationCount, 0, "CallKit keeps the call's audio active")
    }

    func testReapplyThatLeavesTheSpeakerOnDoesNotOverrideAgain() throws {
        coordinator.configureForIncomingCall()
        session.isOutputOnBuiltInReceiver = false
        // On the speaker without an override to clear (as if the category
        // change didn't touch it).
        session.isOutputOnBuiltInSpeaker = true
        _ = try coordinator.acquire(.conversationCapture)

        XCTAssertEqual(session.speakerOverrides, 0, "an override posts a route change: only when it's needed")
    }

    func testOptionsTheSystemAddsStillCountAsTheCallsCategory() throws {
        session.reportsCurrentCategory = true
        session.systemAddedOptions = [.allowBluetoothA2DP]
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        _ = try coordinator.acquire(.conversationCapture)
        session.resetRecordings()

        try coordinator.reassert()

        XCTAssertTrue(session.categoryCalls.isEmpty)
        XCTAssertEqual(session.speakerOverrides, 0)
    }

    func testASpeakerDefaultReportedByTheSessionIsNotTheCallsCategory() throws {
        session.reportsCurrentCategory = true
        session.systemAddedOptions = [.defaultToSpeaker]
        coordinator.configureForIncomingCall()
        let before = session.categoryCalls.count

        _ = try coordinator.acquire(.conversationCapture)

        XCTAssertEqual(session.categoryCalls.count, before + 1, "a speaker default must be cleared, or the Speaker button can't reach the earpiece")
    }

    func testReapplyInANativeCallLeavesTheEarpieceTheUserChose() throws {
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        _ = try coordinator.acquire(.conversationCapture)
        // The Speaker button turned the speaker off.
        session.isOutputOnBuiltInSpeaker = false
        session.isOutputOnBuiltInReceiver = true
        session.resetRecordings()

        try coordinator.reassert()

        XCTAssertEqual(session.speakerOverrides, 0)
        XCTAssertFalse(session.categoryCalls.last?.options.contains(.defaultToSpeaker) ?? true)
    }

    /// Activating CallKit's session again (every acquire, every route
    /// change's reassert) flipped the call screen's Speaker button off
    /// while the sound stayed on the loudspeaker.
    func testActiveCallAudioIsLeftToCallKit() throws {
        session.reportsCurrentCategory = true
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        session.resetRecordings()

        _ = try coordinator.acquire(.conversationCapture)
        _ = try coordinator.acquire(.conversationPlayback)
        try coordinator.reassert()

        XCTAssertEqual(session.activationCount, 0)
        XCTAssertTrue(session.categoryCalls.isEmpty)
        XCTAssertEqual(session.speakerOverrides, 0)
        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
    }

    func testConversationActivatesBeforeCallKitHas() throws {
        coordinator.configureForIncomingCall()
        session.resetRecordings()

        _ = try coordinator.acquire(.conversationCapture)

        XCTAssertEqual(session.activationCount, 1, "call audio that isn't ready yet must not leave capture silent")
    }

    func testConversationActivatesAgainOnceCallKitTookTheAudioBack() throws {
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        _ = try coordinator.acquire(.conversationCapture)
        coordinator.nativeCallAudioDeactivated()
        session.resetRecordings()

        _ = try coordinator.acquire(.conversationPlayback)

        XCTAssertEqual(session.activationCount, 1, "the next acquire activates, even with its policy already applied")
    }

    func testCallEndingUnderALiveConversationRestoresItsOwnPolicy() throws {
        coordinator.configureForIncomingCall()
        _ = try coordinator.acquire(.conversationCapture)
        session.resetRecordings()

        coordinator.nativeCallEnded()

        XCTAssertTrue(session.categoryCalls.last?.options.contains(.defaultToSpeaker) ?? false)
        XCTAssertEqual(session.speakerOverrides, 0)
    }

    func testCallEndingWithNoOwnersLeavesTheSessionAlone() {
        coordinator.configureForIncomingCall()
        session.resetRecordings()

        coordinator.nativeCallEnded()

        XCTAssertTrue(session.categoryCalls.isEmpty)
        XCTAssertTrue(session.activationCalls.isEmpty)
    }

    /// Classic voice holds nothing while Hermes thinks: the call's session
    /// stays up, so the Speaker button's choice survives to the reply.
    func testLastOwnerLeavingInANativeCallKeepsTheSessionAndTheSpeaker() throws {
        session.reportsCurrentCategory = true
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        let capture = try coordinator.acquire(.conversationCapture)
        session.speakerButtonTurnedOn()
        session.resetRecordings()

        coordinator.release(capture)

        XCTAssertEqual(session.deactivationCount, 0, "CallKit deactivates the call's session, not Conduit")
        XCTAssertNil(coordinator.appliedPolicy)

        _ = try coordinator.acquire(.conversationPlayback)

        XCTAssertTrue(session.categoryCalls.isEmpty, "a category change would clear the speaker override")
        XCTAssertEqual(session.speakerOverrides, 0)
        XCTAssertTrue(session.isOutputOnBuiltInSpeaker)
        XCTAssertEqual(session.activationCount, 0, "CallKit keeps the call's audio active")
        XCTAssertEqual(coordinator.appliedPolicy, .conversation)
    }

    func testLastOwnerLeavingAfterTheCallEndedDeactivates() throws {
        coordinator.configureForIncomingCall()
        let capture = try coordinator.acquire(.conversationCapture)
        coordinator.nativeCallEnded()
        session.resetRecordings()

        coordinator.release(capture)

        XCTAssertEqual(session.deactivationCount, 1)
        XCTAssertEqual(session.lastDeactivationOptions, .notifyOthersOnDeactivation)
        XCTAssertNil(coordinator.appliedPolicy)
    }

    func testFailedCallCategoryStillReappliesOnTheNextTransition() throws {
        _ = try coordinator.acquire(.conversationCapture)
        session.categoryError = VoiceAudioSessionMockError.configurationFailed
        coordinator.configureForIncomingCall()
        session.categoryError = nil
        session.resetRecordings()

        _ = try coordinator.acquire(.conversationPlayback)

        XCTAssertEqual(session.categoryCalls.count, 1, "the call's policy must still be applied")
        XCTAssertFalse(session.categoryCalls.last?.options.contains(.defaultToSpeaker) ?? true)
    }

    // MARK: Conversation speech on the speaker

    func testAReplyAfterTheMicrophoneStopsPlaysOnTheSpeaker() throws {
        // Nothing connected: the route is the earpiece.
        let capture = try coordinator.acquire(.conversationCapture)
        XCTAssertEqual(session.speakerOverrides, 0, "listening alone leaves the route to the category")
        _ = try coordinator.acquire(.conversationPlayback)
        XCTAssertEqual(session.speakerOverrides, 1, "the reply goes to the loudspeaker")

        // Half-duplex: the microphone stops while the reply plays, and iOS
        // puts the output back on the earpiece.
        session.isOutputOnBuiltInSpeaker = false
        session.isOutputOnBuiltInReceiver = true
        coordinator.release(capture)

        XCTAssertEqual(session.speakerOverrides, 2)
    }

    func testAReplyAlreadyOnTheSpeakerIsNotOverriddenAgain() throws {
        _ = try coordinator.acquire(.conversationCapture)
        let first = try coordinator.acquire(.conversationPlayback)
        XCTAssertEqual(session.speakerOverrides, 1)
        coordinator.release(first)

        _ = try coordinator.acquire(.conversationPlayback)
        coordinator.ensureConversationSpeaker()

        XCTAssertEqual(session.speakerOverrides, 1, "an override posts a route change: only when it's needed")
    }

    func testAReplyOnHeadphonesOrInTheCarStaysThere() throws {
        // Headphones, Bluetooth or CarPlay: not the earpiece.
        session.isOutputOnBuiltInReceiver = false
        _ = try coordinator.acquire(.conversationCapture)
        _ = try coordinator.acquire(.conversationPlayback)
        coordinator.ensureConversationSpeaker()

        XCTAssertEqual(session.speakerOverrides, 0)
    }

    func testAReplyInACallFromHermesLeavesTheSpeakerToTheCall() throws {
        coordinator.configureForIncomingCall()
        _ = try coordinator.acquire(.conversationCapture)
        _ = try coordinator.acquire(.conversationPlayback)
        coordinator.ensureConversationSpeaker()

        XCTAssertEqual(session.speakerOverrides, 0, "the call's Speaker button owns the route")
    }

    func testStandaloneSpeechIsNotMovedToTheSpeaker() throws {
        _ = try coordinator.acquire(.standalonePlayback)
        coordinator.ensureConversationSpeaker()

        XCTAssertEqual(session.speakerOverrides, 0, "Read Aloud plays through .playback, which never uses the earpiece")
    }

    /// An override posts a route change; one landing on the running engine
    /// stops it and drops what is scheduled, a one-chunk reply entirely.
    /// The reply's route is settled when it takes ownership, before its
    /// engine starts, and is not touched again under its first chunk.
    func testAReplyIsMovedToTheSpeakerBeforeItsEngineStarts() throws {
        _ = try coordinator.acquire(.conversationCapture)
        let session = session!
        var overridesWhenTheEngineStarted: Int?
        let service = AVSpeechPlaybackService(
            coordinator: coordinator,
            makeEngine: {
                RouteObservingOfflineEngine.make {
                    MainActor.assumeIsolated {
                        overridesWhenTheEngineStarted = session.speakerOverrides
                        // The engine starting puts the output back on the earpiece.
                        session.isOutputOnBuiltInSpeaker = false
                        session.isOutputOnBuiltInReceiver = true
                    }
                }
            }
        )
        service.ownershipIntent = .conversationPlayback
        defer { service.stop() }

        _ = try service.enqueuePCM16(Data(count: 480), sampleRate: 24_000)

        XCTAssertEqual(overridesWhenTheEngineStarted, 1, "the reply is on the speaker before its engine starts")
        XCTAssertEqual(session.speakerOverrides, 1, "no override under the scheduled chunk")
    }

    func testSpeakerActivationOutsideACallDoesNothing() {
        coordinator.nativeCallAudioActivated()

        XCTAssertEqual(session.speakerOverrides, 0)
    }
}

/// An offline-rendering engine (no output I/O unit, so no audio server on a
/// hosted simulator) that reports when it starts.
private final class RouteObservingOfflineEngine: AVAudioEngine {
    private var onStart: () -> Void = {}

    static func make(onStart: @escaping () -> Void) -> AVAudioEngine {
        let engine = RouteObservingOfflineEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        try! engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_096)
        precondition(engine.isInManualRenderingMode, "the test engine must render offline")
        engine.onStart = onStart
        return engine
    }

    override func start() throws {
        onStart()
        try super.start()
    }
}

private final class MockVoiceAudioSession: VoiceAudioSessionControlling {
    /// Other media playing keeps standalone speech mixing and ducking
    /// (the pre-#373 policy) unless a test opts out.
    var isOtherAudioPlaying = true
    var isOutputOnBuiltInSpeaker = false
    /// A call answered with nothing connected starts on the earpiece.
    var isOutputOnBuiltInReceiver = true
    private(set) var speakerOverrides = 0
    private(set) var overrideClears = 0
    struct CategoryCall: Equatable {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
    }

    private(set) var categoryCalls: [CategoryCall] = []
    private(set) var activationCalls: [(active: Bool, options: AVAudioSession.SetActiveOptions)] = []
    /// Off by default: every policy transition sets the category.
    var reportsCurrentCategory = false
    /// The session's category as last set. Session state, not a
    /// recording: `resetRecordings()` leaves it, as on a device.
    private var currentCategory: CategoryCall?
    var categoryError: Error?
    var activateError: Error?
    var deactivateError: Error?
    /// Fails the next N activation attempts before recording them, modelling
    /// a one-shot activation failure (category succeeds, activation does
    /// not). Failed attempts are deliberately not recorded, so counts reflect
    /// successful system calls. Note: unlike the call recordings, the failure
    /// knobs are NOT cleared by `resetRecordings()` — clear them explicitly.
    var pendingActivationFailures = 0

    var activationCount: Int { activationCalls.filter(\.active).count }
    var deactivationCount: Int { activationCalls.filter { !$0.active }.count }
    var lastDeactivationOptions: AVAudioSession.SetActiveOptions? {
        activationCalls.last(where: { !$0.active })?.options
    }

    /// Clears what was recorded, not the session's state: the category,
    /// the route and a live speaker override all survive it, as on a device.
    func resetRecordings() {
        categoryCalls.removeAll()
        activationCalls.removeAll()
        speakerOverrides = 0
        overrideClears = 0
    }

    var overrideError: Error?
    private var speakerOverridden = false

    /// CallKit's Speaker button: an override Conduit didn't make.
    func speakerButtonTurnedOn() {
        speakerOverridden = true
        isOutputOnBuiltInSpeaker = true
        isOutputOnBuiltInReceiver = false
    }

    /// Option bits the system adds on its own, reported on top of the
    /// last category set.
    var systemAddedOptions: AVAudioSession.CategoryOptions = []

    /// The production rule: category and mode match, the options cover the
    /// configuration's, and both agree on the speaker default.
    func isConfigured(as configuration: VoiceAudioSessionConfiguration) -> Bool {
        guard reportsCurrentCategory, let last = currentCategory else { return false }
        let reported = last.options.union(systemAddedOptions)
        return last.category == configuration.category
            && last.mode == configuration.mode
            && reported.isSuperset(of: configuration.options)
            && reported.contains(.defaultToSpeaker) == configuration.options.contains(.defaultToSpeaker)
    }

    func overrideOutputToSpeaker() throws {
        if let overrideError { throw overrideError }
        speakerOverrides += 1
        speakerOverridden = true
        isOutputOnBuiltInSpeaker = true
        isOutputOnBuiltInReceiver = false
    }

    func clearOutputOverride() throws {
        if let overrideError { throw overrideError }
        overrideClears += 1
        speakerOverridden = false
        isOutputOnBuiltInSpeaker = false
        isOutputOnBuiltInReceiver = true
    }

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {
        if let categoryError { throw categoryError }
        categoryCalls.append(CategoryCall(category: category, mode: mode, options: options))
        currentCategory = CategoryCall(category: category, mode: mode, options: options)
        // A category change clears a speaker override, as on a device.
        if speakerOverridden {
            speakerOverridden = false
            isOutputOnBuiltInSpeaker = false
            isOutputOnBuiltInReceiver = true
        }
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        if active {
            if pendingActivationFailures > 0 {
                pendingActivationFailures -= 1
                throw VoiceAudioSessionMockError.activationFailed
            }
            if let activateError { throw activateError }
        }
        if !active, let deactivateError { throw deactivateError }
        activationCalls.append((active, options))
    }
}

private enum VoiceAudioSessionMockError: Error {
    case configurationFailed
    case activationFailed
    case deactivationFailed
}

/// Read Aloud never plays under the microphone (issue 1770).
@MainActor
extension VoiceAudioSessionCoordinatorTests {
    func testPlaybackThatGivesWayStopsWhenTheMicrophoneIsTaken() async throws {
        var gaveWay = false
        let playback = try coordinator.acquire(.standalonePlayback) { gaveWay = true }

        _ = try coordinator.acquire(.conversationCapture)
        for _ in 0..<100 where !gaveWay { await Task.yield() }

        XCTAssertTrue(gaveWay, "dictation or a call taking the microphone ends Read Aloud")
        coordinator.release(playback)
    }

    func testStandalonePlaybackInANativeCallLeavesCallKitsSession() throws {
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        session.resetRecordings()

        let clip = try coordinator.acquire(.standalonePlayback)

        XCTAssertTrue(session.categoryCalls.isEmpty, "the call's category stays")
        XCTAssertEqual(session.activationCount, 0, "CallKit keeps the call's audio active")
        XCTAssertEqual(coordinator.appliedPolicy, .standalonePlayback)

        coordinator.release(clip)
        XCTAssertEqual(session.deactivationCount, 0, "CallKit deactivates the call's session, not Conduit")
    }

    func testStandalonePlaybackAfterTheNativeCallTakesTheSessionAgain() throws {
        coordinator.configureForIncomingCall()
        coordinator.nativeCallAudioActivated()
        _ = try coordinator.acquire(.standalonePlayback)
        session.resetRecordings()

        coordinator.nativeCallEnded()

        XCTAssertEqual(session.categoryCalls.last?.category, .playback)
        XCTAssertEqual(session.activationCount, 1)
    }

    func testNativeCallEndedDeactivatesWhenConduitSelfActivatedAndLeasesEmpty() throws {
        coordinator.configureForIncomingCall()
        // Conduit activates before CallKit activates call audio.
        let capture = try coordinator.acquire(.conversationCapture)
        XCTAssertEqual(session.activationCount, 1)
        // Releasing while still in the native call defers deactivation.
        coordinator.release(capture)
        XCTAssertEqual(session.deactivationCount, 0)

        // Ending the call with no leases left deactivates and notifies others.
        coordinator.nativeCallEnded()

        XCTAssertEqual(session.deactivationCount, 1)
        XCTAssertEqual(session.lastDeactivationOptions, .notifyOthersOnDeactivation)
    }

    func testNativeCallConfiguredOverAlreadyActiveSessionDeactivatesWhenCallEndsWithoutCallKitAudio() throws {
        // Conduit already owns an active session before CallKit rings.
        let capture = try coordinator.acquire(.conversationCapture)
        XCTAssertEqual(session.activationCount, 1)

        // Incoming call configured (and even overlapping configureForIncomingCall)
        // must preserve selfActivatedDuringNativeCall while CallKit hasn't activated audio.
        coordinator.configureForIncomingCall()
        coordinator.configureForIncomingCall()
        coordinator.release(capture)
        XCTAssertEqual(session.deactivationCount, 0)

        coordinator.nativeCallEnded()

        XCTAssertEqual(session.deactivationCount, 1)
        XCTAssertEqual(session.lastDeactivationOptions, .notifyOthersOnDeactivation)
    }
}
