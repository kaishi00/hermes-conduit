//
//  HermesWatchCalls.swift
//  Conduit Watch
//
//  Calls from Hermes ringing on the Watch (designs/hermes-calls-watch.md).
//  iOS doesn't pass Conduit's CallKit call to the Watch, so the relay sends
//  each call here too, on the Watch app's own PushKit token, and the Watch
//  shows its own incoming call. Answering here starts a Watch voice call
//  that opens with what Hermes called about: the iPhone got the same call
//  and builds the opening. Answering or declining on either device tells
//  the relay, which stops the other one ringing; the iPhone's ringing call
//  cuts its link to the Watch, so the two can't tell each other. The app
//  stays in the background under the call screen, where its link to the
//  iPhone is down too, so an answer's start goes to the iPhone with the
//  relay's stop, and the call's session comes back through the relay
//  (HermesRingHandoff). With a headset (AirPods) on the iPhone, the iPhone
//  keeps the call instead, so it plays there as a phone call does, and this
//  call screen keeps Mute and End through the relay (HermesRingControl,
//  #1204).
//

import AVFAudio
import CallKit
import Combine
import Foundation
import PushKit

@MainActor
final class HermesWatchCalls: NSObject {
    static let shared = HermesWatchCalls()

    /// How long a call rings before it's missed, as on the iPhone.
    static let ringsFor: Duration = .seconds(45)
    /// A call this late has rung out on the iPhone already.
    static let lateAfter: TimeInterval = 90
    /// How long an answered call waits for CallKit's audio.
    static let audioWait: Duration = .seconds(3)

    /// Calls ring in this build: off (Info.plist ConduitHermesCallsRing, as
    /// on the iPhone), the Watch never asks for a call token.
    static var ringingBuilt: Bool {
        Bundle.main.object(forInfoDictionaryKey: "ConduitHermesCallsRing") as? Bool ?? true
    }

    private var registry: PKPushRegistry?
    private var provider: CXProvider?
    private let callController = CXCallController()
    private var cancellables: Set<AnyCancellable> = []

    /// The Watch's PushKit token, once PushKit has answered this launch.
    private var token: String?
    private var tokenKnown = false
    /// What the iPhone was last sent this launch.
    private var sentToken: String?
    private var sentKey: Data?
    private var sentEngine: WatchVoiceEngine?
    private var hasSentToken = false
    /// Seals an answered call's start and session at the relay; the iPhone
    /// gets it with the token. Nil while the Keychain can't be read.
    private var handoffKey: Data?

    private struct Call {
        let ring: HermesRing
        /// Who the call says is calling (HermesCallerName).
        let callerName: String
        /// The calling profile, whose address the call rings from.
        let profile: String?
        var answered = false
        var unanswered: Task<Void, Never>?
        var work: Task<Void, Never>?
        /// The iPhone kept it on its headset (#1204): reads its Mute and
        /// End, which this call screen shares through the ring's control.
        var following: Task<Void, Never>?
        /// The ring's control as last read or posted here, so a change it
        /// brought isn't posted back.
        var controlMuted = false
        /// The iPhone ended it: nothing to tell it.
        var phoneEnded = false
    }
    /// Calls reported to CallKit and not ended.
    private var calls: [UUID: Call] = [:]
    /// The call whose Watch voice call is running.
    private var voiceCall: UUID?
    /// Rings settled here or on the iPhone, for a call push that comes
    /// again, or after the stop.
    private var settledRings: [String: Date] = [:]
    private var audioActive = false
    private var audioWaiters: [CheckedContinuation<Void, Never>] = []

    /// A call from Hermes is ringing or answered: opening the app starts no
    /// other call.
    var holdsCall: Bool { !calls.isEmpty }

    /// At launch, before it returns: a call that launched the app waits on
    /// the PushKit registry.
    func activate() {
        guard registry == nil, Self.ringingBuilt else { return }
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        // An address a contact can hold, so a Focus can allow Hermes.
        configuration.supportedHandleTypes = HermesCallerName.handleTypes
        // A Hermes call can't be called back from the Phone app.
        configuration.includesCallsInRecents = false
        let provider = CXProvider(configuration: configuration)
        // On the main queue, like the PushKit registry: the delegate
        // methods assume it.
        provider.setDelegate(self, queue: .main)
        self.provider = provider
        handoffKey = HermesRingHandoffKey.loadOrCreate()
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        self.registry = registry
        WatchLink.shared.$isActivated
            .filter { $0 }
            .sink { [weak self] _ in WatchVoiceMain.async { self?.sendToken() } }
            .store(in: &cancellables)
        WatchVoiceCall.shared.$phase
            .sink { [weak self] phase in self?.voicePhaseChanged(phase) }
            .store(in: &cancellables)
        // Calls ring here only while this voice can start (WatchCallVoices):
        // the iPhone hears of every change. Read once it's set: the
        // publisher fires before.
        WatchVoiceCall.shared.$engine
            .dropFirst()
            .sink { [weak self] _ in WatchVoiceMain.async { self?.sendToken() } }
            .store(in: &cancellables)
    }

    // MARK: The token

    /// Queued to the iPhone, which hands it to the relay, with the handoff
    /// key and the voice an answered call starts with. Once a launch at
    /// least, so an iPhone that lost them gets them again.
    private func sendToken() {
        if handoffKey == nil { handoffKey = HermesRingHandoffKey.loadOrCreate() }
        let engine = WatchVoiceCall.shared.engine
        // No token on watchOS 10, where calls get no network (#1346): the
        // iPhone rings alone.
        let token = WatchVoiceCall.callsWork ? self.token : nil
        // On watchOS 10 the nil token is known without PushKit's answer.
        guard tokenKnown || !WatchVoiceCall.callsWork, !hasSentToken || sentToken != token || sentKey != handoffKey || sentEngine != engine else { return }
        // Not linked yet: sent once the link is up.
        guard WatchLink.shared.queue(.callsToken(token: token, key: handoffKey.map(WatchToolSeal.base64URL), engine: engine.callVoice.rawValue, phoneHeadset: true)) else { return }
        sentToken = token
        sentKey = handoffKey
        sentEngine = engine
        hasSentToken = true
        WatchCallLog.shared.note("hermesCallsToken", ["token": token != nil, "key": handoffKey != nil, "engine": engine.callVoice.rawValue])
    }

    // MARK: Ringing

    private func receive(_ userInfo: [AnyHashable: Any], completion: @escaping () -> Void) {
        guard let provider else {
            completion()
            return
        }
        if let settled = HermesRingSettled.from(userInfo) {
            stopRinging(settled, provider: provider, completion: completion)
            return
        }
        let ring = HermesRing.from(userInfo)
        let late = HermesRingPush.sentAt(userInfo).map { Date().timeIntervalSince($0) > Self.lateAfter } ?? false
        // One call at a time; a Watch voice call already on keeps it, and so does a call with a bot shared
        // with them: a ring would pause its microphone. The iPhone rings either way.
        let busy = !calls.isEmpty || WatchVoiceCall.shared.isActive || WatchGuestLiveCall.isAnyOn
        // The iPhone's stop came first.
        let settled = ring.map { settledRings[$0.id] != nil } ?? false
        let id = UUID()
        let rings = ring != nil && !late && !busy && !settled && WatchVoiceCall.callsWork
        let callerName = Self.callerName(userInfo)
        let profile = HermesRingPush.caller(userInfo).profile
        if rings, let ring {
            calls[id] = Call(ring: ring, callerName: callerName, profile: profile)
            setRingtone(HermesRingtoneStore().ringtone(profile: profile), on: provider)
        }
        WatchCallLog.shared.note("hermesCallPush", ["ring": ring != nil, "late": late, "busy": busy, "settled": settled, "callsWork": WatchVoiceCall.callsWork, "engine": "\(WatchVoiceCall.shared.engine)"])
        // Every VoIP push is reported before this returns, even one that
        // can't ring here (the iPhone rings it).
        provider.reportNewIncomingCall(with: id, update: Self.update(callerName: callerName, profile: profile)) { error in
            Task { @MainActor in
                defer { completion() }
                if let error {
                    self.calls[id] = nil
                    WatchCallLog.shared.note("hermesCallNotShown", ["error": error.localizedDescription])
                    return
                }
                guard rings, self.calls[id] != nil else {
                    provider.reportCall(with: id, endedAt: Date(), reason: late ? .unanswered : .failed)
                    return
                }
                if let ring {
                    HermesRingSettler.follow(ring, on: .watch, active: { [weak self] in
                        guard let call = self?.calls[id] else { return false }
                        return !call.answered && call.ring.id == ring.id
                    }, receive: { [weak self] stop in
                        self?.finish(id, reason: stop.outcome == .answered ? .answeredElsewhere : .declinedElsewhere)
                    })
                }
                self.calls[id]?.unanswered = Task {
                    do { try await Task.sleep(for: Self.ringsFor) } catch { return }
                    guard self.calls[id]?.answered == false else { return }
                    WatchCallLog.shared.note("hermesCallUnanswered")
                    self.finish(id, reason: .unanswered)
                }
            }
        }
    }

    /// The iPhone answered or declined a call that rang on both: this one
    /// stops. Reported too, as every VoIP push is: a call still here again
    /// under its own id, which CallKit already has; any other is reported
    /// and ended at once.
    private func stopRinging(_ settled: HermesRingSettled, provider: CXProvider, completion: @escaping () -> Void) {
        let id = calls.first { $0.value.ring.id == settled.id }?.key ?? UUID()
        let reason: CXCallEndedReason = settled.outcome == .answered ? .answeredElsewhere : .declinedElsewhere
        noteSettled(settled.id)
        WatchCallLog.shared.note("hermesCallSettledOnPhone", ["outcome": settled.outcome.rawValue, "here": calls[id] != nil])
        provider.reportNewIncomingCall(with: id, update: Self.update(callerName: calls[id]?.callerName ?? HermesCallerName.fallback, profile: calls[id]?.profile)) { _ in
            Task { @MainActor in
                if let call = self.calls[id] {
                    // Answered here too: `connect` settles that race.
                    if !call.answered { self.finish(id, reason: reason) }
                } else {
                    provider.reportCall(with: id, endedAt: Date(), reason: reason)
                }
                completion()
            }
        }
    }

    private func noteSettled(_ ringID: String) {
        let now = Date()
        settledRings = settledRings.filter { now.timeIntervalSince($0.value) < 600 }
        settledRings[ringID] = now
    }

    private static func update(callerName: String, profile: String?) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = HermesCallerName.callHandle(profile: profile)
        update.localizedCallerName = callerName
        update.hasVideo = false
        return update
    }

    /// The calling bot and the job, when the push carries them in the
    /// clear; "Hermes" for a sealed one, which only the iPhone can open.
    /// The main profile goes by the name the iPhone last shared.
    private static func callerName(_ userInfo: [AnyHashable: Any]) -> String {
        let caller = HermesRingPush.caller(userInfo)
        let names = UserDefaults.standard.dictionary(forKey: mainProfileNamesKey) as? [String: String]
        let active = UserDefaults.standard.string(forKey: activeDashboardKey)
        let mainName = HermesCallerName.mainName(dashboardID: caller.dashboardID, in: names, activeDashboardID: active)
        return HermesCallerName.line(
            name: HermesCallerName.name(profile: caller.profile, mainName: mainName, profileName: HermesRingPush.profileName(userInfo)),
            title: HermesRingPush.title(userInfo)
        )
    }

    private nonisolated static let mainProfileNamesKey = "hermesCalls.mainProfileNames"
    private nonisolated static let activeDashboardKey = "hermesCalls.activeDashboardID"

    /// Kept for a call that launches the app before the iPhone's context
    /// is read; nil (an older iPhone app) keeps the last.
    nonisolated static func keepMainProfileNames(_ context: WatchPhoneContext?) {
        guard let context, let names = context.mainProfileNames else { return }
        UserDefaults.standard.set(names, forKey: mainProfileNamesKey)
        UserDefaults.standard.set(context.activeDashboardID, forKey: activeDashboardKey)
    }

    /// The ringtones picked on the iPhone, kept for a call that launches
    /// the app before the iPhone's context is read (issue 2445).
    nonisolated static func keepRingtones(_ context: WatchPhoneContext?) {
        HermesRingtoneStore().keep(context)
    }

    /// The calling bot's ringtone, set as its call is about to be
    /// reported: the provider rings every call with the sound it holds
    /// then. A sealed push names no profile, so it rings with every bot's.
    private func setRingtone(_ ringtone: HermesRingtone, on provider: CXProvider) {
        let sound = ringtone.ringtoneSound
        let configuration = provider.configuration
        guard configuration.ringtoneSound != sound else { return }
        configuration.ringtoneSound = sound
        provider.configuration = configuration
    }

    // MARK: Answering

    private func answer(_ action: CXAnswerCallAction) {
        let id = action.callUUID
        guard let call = calls[id], !call.answered else {
            action.fail()
            return
        }
        calls[id]?.answered = true
        calls[id]?.unanswered?.cancel()
        // CallKit activates the audio session as it's set up here: the
        // Watch call's own setup, so its start changes nothing.
        do {
            try AVAudioSession.sharedInstance().setWatchCallCategory()
        } catch {
            WatchCallLog.shared.note("hermesCallSessionFailed", ["error": error.localizedDescription])
        }
        action.fulfill()
        calls[id]?.work = Task { await self.connect(id, ring: call.ring) }
    }

    /// Tells the relay (the iPhone stops ringing, and gets the call's
    /// start) while CallKit's audio comes up, then starts the Watch voice
    /// call, which fetches its session from the relay.
    private func connect(_ id: UUID, ring: HermesRing) async {
        // A Watch call the user started meanwhile keeps going, and the
        // iPhone goes on ringing: nothing is settled.
        let engine = WatchVoiceCall.shared.engine
        guard !WatchVoiceCall.shared.isActive else {
            WatchCallLog.shared.note("hermesCallNotConnected", ["busy": true])
            finish(id, reason: .failed)
            return
        }
        noteSettled(ring.id)
        let answer = handoffKey.map { HermesRingAnswer(ring: ring, callID: UInt32.random(in: 1...UInt32.max), key: $0) }
        let start = answer.flatMap { HermesRingHandoff.sealStart(WatchVoiceCall.startRequest(engine: engine, callID: $0.callID, ring: ring.id), answer: $0) }
        let settling = Task { await HermesRingSettler.settle(ring, by: .watch, outcome: .answered, start: start) }
        await waitForAudio()
        let settled = await settling.value
        guard calls[id] != nil, !Task.isCancelled else { return }
        WatchCallLog.shared.note("hermesCallAnswered", ["settled": "\(settled)", "audio": audioActive, "start": start != nil])
        // The iPhone got there first: the call is there. Declined there
        // first, the decline stands, unlike on the iPhone: the iPhone has
        // already told Hermes the call was declined.
        if case .alreadySettled(let outcome, by: .phone) = settled {
            finish(id, reason: outcome == .answered ? .answeredElsewhere : .declinedElsewhere)
            return
        }
        // Or started while CallKit's audio came up.
        guard !WatchVoiceCall.shared.isActive else {
            finish(id, reason: .failed)
            return
        }
        voiceCall = id
        // Only a start the relay took, or may have taken (no answer came
        // back), reaches the iPhone.
        WatchVoiceCall.shared.start(ring: ring.id, answer: settled.mayFetchHandoff && start != nil ? answer : nil, engine: engine)
    }

    /// The Watch voice call ended (hung up on its screen, or it failed):
    /// so does the CallKit call.
    private func voicePhaseChanged(_ phase: WatchVoiceCall.Phase) {
        if phase == .onPhone, let id = voiceCall {
            followPhone(id)
            return
        }
        guard let id = voiceCall, case .ended = phase else { return }
        voiceCall = nil
        guard let call = calls.removeValue(forKey: id) else { return }
        call.work?.cancel()
        leavePhone(call)
        callController.request(CXTransaction(action: CXEndCallAction(call: id))) { [weak self] error in
            guard let error else { return }
            WatchVoiceMain.async {
                WatchCallLog.shared.note("hermesCallEndFailed", ["error": error.localizedDescription])
                self?.provider?.reportCall(with: id, endedAt: Date(), reason: .remoteEnded)
            }
        }
    }

    // MARK: Kept on the iPhone (#1204)

    /// The iPhone kept the call on its headset: its Mute and End come here.
    private func followPhone(_ id: UUID) {
        guard let ring = calls[id]?.ring, calls[id]?.following == nil else { return }
        WatchCallLog.shared.note("hermesCallOnPhone")
        calls[id]?.following = Task {
            await HermesRingControl.follow(ring, after: 0, rewrite: {
                // The relay restarted: this call's mute again.
                guard let muted = self.calls[id]?.controlMuted else { return false }
                return await HermesRingControl.set(ring, by: .watch, muted: muted, attempts: 5) != nil
            }, changed: { state in
                self.phoneControlChanged(id, state: state)
            })
        }
    }

    private func phoneControlChanged(_ id: UUID, state: HermesRingControl.State) {
        guard calls[id] != nil, voiceCall == id else { return }
        if state.ended {
            WatchCallLog.shared.note("hermesCallEndedOnPhone")
            calls[id]?.phoneEnded = true
            WatchVoiceCall.shared.endOnPhone()
            return
        }
        guard calls[id]?.controlMuted != state.muted else { return }
        calls[id]?.controlMuted = state.muted
        WatchVoiceCall.shared.phoneMuted(state.muted)
        // The call screen's Mute shows it too.
        callController.request(CXTransaction(action: CXSetMutedCallAction(call: id, muted: state.muted))) { _ in }
    }

    /// Muted or unmuted here, on the call the iPhone kept: it hears.
    func phoneCallMuted(_ muted: Bool) {
        guard let id = voiceCall, calls[id]?.ring != nil else { return }
        // Tapped before the call screen's phase change reached here.
        followPhone(id)
        guard let call = calls[id], call.following != nil, call.controlMuted != muted else { return }
        calls[id]?.controlMuted = muted
        WatchCallLog.shared.note("hermesCallMuteToPhone", ["muted": muted])
        let ring = call.ring
        Task {
            // Until it lands, or a newer mute or the call's end takes over.
            for round in 1...12 {
                guard self.calls[id]?.controlMuted == muted else { return }
                if await HermesRingControl.set(ring, by: .watch, muted: muted, attempts: 5) != nil { return }
                guard round < 12 else { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// The call the iPhone kept ended here: so does the iPhone's.
    private func leavePhone(_ call: Call) {
        guard let following = call.following else { return }
        following.cancel()
        guard !call.phoneEnded else { return }
        WatchCallLog.shared.note("hermesCallEndToPhone")
        let ring = call.ring
        ProcessInfo.processInfo.performExpiringActivity(withReason: "conduit.hermesCall.endOnPhone") { expired in
            guard !expired else { return }
            let finished = DispatchSemaphore(value: 0)
            Task {
                _ = await HermesRingControl.set(ring, by: .watch, ended: true, attempts: 5)
                finished.signal()
            }
            _ = finished.wait(timeout: .now() + 12)
        }
    }

    private func waitForAudio() async {
        guard !audioActive else { return }
        let timeout = Task {
            try? await Task.sleep(for: Self.audioWait)
            guard !Task.isCancelled else { return }
            self.resumeAudioWaiters()
        }
        await withCheckedContinuation { audioWaiters.append($0) }
        timeout.cancel()
    }

    private func resumeAudioWaiters() {
        let waiters = audioWaiters
        audioWaiters = []
        waiters.forEach { $0.resume() }
    }

    // MARK: Ending

    /// The Watch ends the call: CallKit hears why.
    private func finish(_ id: UUID, reason: CXCallEndedReason) {
        guard let call = calls.removeValue(forKey: id) else { return }
        // Rung out, or ended any other way: the same call never rings again.
        noteSettled(call.ring.id)
        call.unanswered?.cancel()
        call.work?.cancel()
        leavePhone(call)
        if voiceCall == id { voiceCall = nil }
        provider?.reportCall(with: id, endedAt: Date(), reason: reason)
    }

    /// The user declined, or hung up from the Watch's call controls.
    private func end(_ action: CXEndCallAction) {
        let id = action.callUUID
        guard let call = calls.removeValue(forKey: id) else {
            action.fulfill()
            return
        }
        call.unanswered?.cancel()
        call.work?.cancel()
        leavePhone(call)
        action.fulfill()
        if call.answered {
            WatchCallLog.shared.note("hermesCallHungUp")
            if voiceCall == id {
                voiceCall = nil
                WatchVoiceCall.shared.end()
            }
        } else {
            // Declined here: the iPhone stops ringing, and tells Hermes.
            WatchCallLog.shared.note("hermesCallDeclined")
            noteSettled(call.ring.id)
            Self.settleBeforeSuspending(call.ring, outcome: .declined)
        }
    }

    /// Tells the relay while watchOS may suspend the app right after (a
    /// decline from the call screen): asks for the time to finish.
    private static func settleBeforeSuspending(_ ring: HermesRing, outcome: HermesRingOutcome) {
        ProcessInfo.processInfo.performExpiringActivity(withReason: "conduit.hermesCall.settle") { expired in
            guard !expired else { return }
            let finished = DispatchSemaphore(value: 0)
            Task {
                _ = await HermesRingSettler.settle(ring, by: .watch, outcome: outcome)
                finished.signal()
            }
            _ = finished.wait(timeout: .now() + 12)
        }
    }
}

// MARK: - PushKit

extension HermesWatchCalls: PKPushRegistryDelegate {
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
        MainActor.assumeIsolated {
            guard registry === self.registry else { return }
            self.token = token
            self.tokenKnown = true
            self.sendToken()
        }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        MainActor.assumeIsolated {
            guard registry === self.registry else { return }
            self.token = nil
            self.tokenKnown = true
            self.sendToken()
        }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        let userInfo = payload.dictionaryPayload
        // The registry delivers on the main queue; the call is reported
        // before this returns.
        MainActor.assumeIsolated {
            self.receive(userInfo, completion: completion)
        }
    }
}

// MARK: - CallKit

extension HermesWatchCalls: CXProviderDelegate {
    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated {
            WatchCallLog.shared.note("hermesCallReset")
            for call in self.calls.values {
                call.unanswered?.cancel()
                call.work?.cancel()
                self.leavePhone(call)
            }
            self.calls = [:]
            self.audioActive = false
            self.resumeAudioWaiters()
            if self.voiceCall != nil {
                self.voiceCall = nil
                WatchVoiceCall.shared.end()
            }
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        MainActor.assumeIsolated { self.answer(action) }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        MainActor.assumeIsolated { self.end(action) }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        MainActor.assumeIsolated {
            guard self.calls[action.callUUID]?.answered == true, self.voiceCall == action.callUUID else {
                action.fail()
                return
            }
            if WatchVoiceCall.shared.isMuted != action.isMuted { WatchVoiceCall.shared.toggleMute() }
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            WatchCallLog.shared.note("hermesCallAudioOn")
            self.audioActive = true
            self.resumeAudioWaiters()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated {
            WatchCallLog.shared.note("hermesCallAudioOff")
            self.audioActive = false
        }
    }

    nonisolated func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        action.fail()
    }
}
