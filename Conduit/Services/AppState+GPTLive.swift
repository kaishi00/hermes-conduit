//
//  AppState+GPTLive.swift
//  Conduit
//
//  GPT-Live: its settings and billing, its briefing, and opening and
//  closing a call, CarPlay included. Moved out of AppState.swift (issue
//  828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - GPT-Live

    /// Retains the exact clarify activity for a GPT-Live call's bound chat.
    /// The call may be minimised or the user may navigate away before the
    /// model emits its answer delegation, so a later answer cannot look up a
    /// current visible card or send chat text as a substitute.
    func noteGPTLiveClarifyActivity(_ activity: ClarifyActivity, sessionID: String) {
        captureGPTLiveClarifyActivity(activity, sessionID: sessionID, starting: false)
    }

    func captureGPTLiveClarifyActivity(_ activity: ClarifyActivity, sessionID: String, starting: Bool) {
        let profile = voiceBackgroundJobSupervisor.liveThread?.profile ?? callProfileOffScreen ?? voiceCallProfile
        guard (starting || isGPTLiveActive),
              openChatWaitingApprovals.isEmpty, openChatWaitingQuestions.count == 1,
              !activity.requestId.hasPrefix(PendingDecisionPayload.relayRequestPrefix) else { return }
        let ownsSession = voiceBackgroundJobSupervisor.liveThread?.owns(sessionID: sessionID) == true
            || liveHermesCall?.sessionIDs.contains(sessionID) == true
        guard ownsSession else { return }
        voiceBackgroundJobSupervisor.noteCallChatQuestion(
            activity,
            sessionID: sessionID,
            profile: profile
        )
    }

    func setGPTLiveEnabled(_ enabled: Bool) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        guard preferences.gptLiveEnabled != enabled || (enabled && (preferences.qwenLiveEnabled || preferences.geminiLiveEnabled || preferences.grokLiveEnabled || preferences.localLiveEnabled)) else { return }
        objectWillChange.send()
        preferences.gptLiveEnabled = enabled
        // One live voice engine per profile: turning GPT-Live on turns the others off.
        if enabled {
            preferences.qwenLiveEnabled = false
            preferences.geminiLiveEnabled = false
            preferences.grokLiveEnabled = false
            preferences.localLiveEnabled = false
        }
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
        if enabled {
            closeClassicConversationForLiveMode()
            closeQwenLiveConversation()
            closeGeminiLiveConversation()
            closeGrokLiveConversation()
            closeLocalLiveConversation()
        } else {
            closeGPTLiveConversation()
        }
        CarPlayVoiceCoordinator.shared.voiceModeChanged(in: self)
    }

    /// The voice GPT-Live speaks with on this profile; nil is the host's
    /// configured voice.
    var gptLiveVoice: String? {
        loadVoiceProfilePreferences(profile: activeProfile).gptLiveVoice
    }

    /// Applies from the next GPT-Live conversation.
    func setGPTLiveVoice(_ voice: String?) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let stored = voice.flatMap { $0.isEmpty ? nil : $0 }
        guard preferences.gptLiveVoice != stored else { return }
        objectWillChange.send()
        preferences.gptLiveVoice = stored
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
    }

    // MARK: GPT-Live billing (#559)

    /// Who pays for this profile's GPT-Live calls, as chosen in Settings.
    var gptLiveBilling: GPTLiveBilling {
        loadVoiceProfilePreferences(profile: activeProfile).resolvedGPTLiveBilling
    }

    /// Applies from the next GPT-Live conversation. Settings only calls it
    /// with `.api` or `.nous` after the user confirmed what it costs.
    func setGPTLiveBilling(_ billing: GPTLiveBilling) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let stored: GPTLiveBilling? = billing == .subscription ? nil : billing
        guard preferences.gptLiveBilling != stored else { return }
        objectWillChange.send()
        preferences.gptLiveBilling = stored
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
        Task { await refreshWatchCallVoices() }
    }

    /// The path the next GPT-Live call asks the host for. A call Hermes
    /// placed stays on the subscription unless the user allowed the chosen
    /// path for those too: nobody is billed for a call they didn't start
    /// without having said so.
    var gptLiveCallBilling: GPTLiveBilling {
        // A reconnect goes on with what the call started on, whatever was
        // picked for the next one meanwhile.
        if let gptLiveStartedBilling { return gptLiveStartedBilling }
        // The call's own profile's, a call that went on across a switch included.
        let preferences = loadCallVoicePreferences(profile: voiceCallProfile)
        return Self.gptLiveBilling(preferences, hermesCall: liveHermesCall != nil || pendingHermesCall != nil)
    }

    static func gptLiveBilling(_ preferences: VoiceProfilePreferences, hermesCall: Bool) -> GPTLiveBilling {
        let chosen = preferences.resolvedGPTLiveBilling
        guard hermesCall else { return chosen }
        switch chosen {
        case .subscription: return .subscription
        case .api: return preferences.gptLiveAPIHermesCalls == true ? .api : .subscription
        case .nous: return preferences.gptLiveNousHermesCalls == true ? .nous : .subscription
        }
    }

    /// Who pays for a GPT-Live call on the Watch: the same, but the host's
    /// Watch bridge never uses the API key, so that choice is the
    /// subscription there.
    func watchGPTLiveBilling(profile: String, hermesCall: Bool = false) -> GPTLiveBilling {
        let billing = Self.gptLiveBilling(loadVoiceProfilePreferences(profile: profile), hermesCall: hermesCall)
        return billing == .api ? .subscription : billing
    }

    /// The voice for the next call, from the list of the path it's billed on.
    var gptLiveCallVoice: String? {
        // A Bot Chat's call: the bot's own pick where it has one.
        let preferences = callSpeakerVoicePreferences
        return Self.gptLiveVoice(preferences, billing: gptLiveCallBilling)
    }

    static func gptLiveVoice(_ preferences: VoiceProfilePreferences, billing: GPTLiveBilling) -> String? {
        switch billing {
        case .subscription: return preferences.gptLiveVoice
        case .api: return preferences.gptLiveAPIVoice
        case .nous: return preferences.gptLiveNousVoice
        }
    }

    /// Settings' check of GPT-Live on `billing`. The Watch hears of it only
    /// when it was this profile's: a call under way is asked about on its
    /// own profile and dashboard, and either can be switched meanwhile.
    func checkGPTLive(_ billing: GPTLiveBilling) async throws -> GPTLiveAvailability {
        let profile = activeProfile
        let dashboard = activeDashboardID
        let isOwn = voiceCallSpeakerProfile == profile && callDashboardOffScreen == nil
        let status = try await gptLiveClient.availability(billing: billing)
        if isOwn, activeDashboardID == dashboard {
            // The Watch's GPT-Live never runs on the API key: a check of a
            // path it doesn't use says nothing about it.
            noteWatchGPTLive(ready: status.isAvailable, on: billing, profile: profile)
        }
        return status
    }

    /// A check of GPT-Live on `billing`, for the Watch: its own calls and
    /// the calls from Hermes it answers can be billed differently, and
    /// each is known by its own path's check.
    func noteWatchGPTLive(ready: Bool, on billing: GPTLiveBilling, profile: String? = nil) {
        let checked = profile ?? activeProfile
        let own = watchGPTLiveBilling(profile: checked)
        let answering = watchGPTLiveBilling(profile: checked, hermesCall: true)
        if billing == own { noteWatchCallVoice(.gptLive, ready: ready, profile: profile) }
        if own == answering {
            noteWatchCallVoice(.gptLive, answersCalls: nil, profile: profile)
        } else if billing == answering {
            noteWatchCallVoice(.gptLive, answersCalls: ready, profile: profile)
        }
    }

    var gptLiveNousVoice: String? {
        loadVoiceProfilePreferences(profile: activeProfile).gptLiveNousVoice
    }

    func setGPTLiveNousVoice(_ voice: String?) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let stored = voice.flatMap { $0.isEmpty ? nil : $0 }
        guard preferences.gptLiveNousVoice != stored else { return }
        objectWillChange.send()
        preferences.gptLiveNousVoice = stored
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
    }

    var gptLiveNousHermesCalls: Bool {
        loadVoiceProfilePreferences(profile: activeProfile).gptLiveNousHermesCalls ?? false
    }

    func setGPTLiveNousHermesCalls(_ allowed: Bool) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let stored: Bool? = allowed ? true : nil
        guard preferences.gptLiveNousHermesCalls != stored else { return }
        objectWillChange.send()
        preferences.gptLiveNousHermesCalls = stored
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
        // Which path has to be ready for the Watch to ring changed.
        Task { await refreshWatchCallVoices() }
    }

    var gptLiveAPIVoice: String? {
        loadVoiceProfilePreferences(profile: activeProfile).gptLiveAPIVoice
    }

    func setGPTLiveAPIVoice(_ voice: String?) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let stored = voice.flatMap { $0.isEmpty ? nil : $0 }
        guard preferences.gptLiveAPIVoice != stored else { return }
        objectWillChange.send()
        preferences.gptLiveAPIVoice = stored
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
    }

    var gptLiveAPIHermesCalls: Bool {
        loadVoiceProfilePreferences(profile: activeProfile).gptLiveAPIHermesCalls ?? false
    }

    func setGPTLiveAPIHermesCalls(_ allowed: Bool) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let stored: Bool? = allowed ? true : nil
        guard preferences.gptLiveAPIHermesCalls != stored else { return }
        objectWillChange.send()
        preferences.gptLiveAPIHermesCalls = stored
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
    }

    /// Minutes an API-key or Nous-credits call may run; 0 is no limit.
    var gptLiveAPIMaxMinutes: Int {
        GPTLiveAPICallLimit.minutes(loadVoiceProfilePreferences(profile: activeProfile).gptLiveAPIMaxMinutes)
    }

    func setGPTLiveAPIMaxMinutes(_ minutes: Int) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let stored: Int? = minutes == GPTLiveAPICallLimit.defaultMinutes ? nil : max(0, minutes)
        guard preferences.gptLiveAPIMaxMinutes != stored else { return }
        objectWillChange.send()
        preferences.gptLiveAPIMaxMinutes = stored
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
    }

    /// Whether GPT-Live gets the Hermes host's memory on this profile. Off
    /// until the user turns it on: it sends that memory to OpenAI.
    var gptLiveMemoryEnabled: Bool {
        loadVoiceProfilePreferences(profile: activeProfile).gptLiveMemory ?? false
    }

    /// Enabling takes effect on a new call. Revocation also fences reads
    /// already in flight, even if the setting is turned back on immediately.
    func setGPTLiveMemoryEnabled(_ enabled: Bool) {
        if !enabled, connection == nil { disableOfflineWatchMemory(.gptLive) }
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let stored: Bool? = enabled ? true : nil
        guard preferences.gptLiveMemory != stored else { return }
        objectWillChange.send()
        preferences.gptLiveMemory = stored
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
        // Only the call this preference is for: one that runs as another bot,
        // or on another dashboard, keeps what it queued.
        if !enabled, callProfileOffScreen == nil { revokeGPTLiveMemory() }
    }

    /// Whether GPT-Live speaks as the profile's SOUL.md persona. Off until
    /// the user turns it on: it sends SOUL.md to OpenAI.
    var gptLivePersonalityEnabled: Bool {
        loadVoiceProfilePreferences(profile: activeProfile).gptLivePersonality ?? false
    }

    /// Applies from the next GPT-Live conversation.
    func setGPTLivePersonalityEnabled(_ enabled: Bool) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let stored: Bool? = enabled ? true : nil
        guard preferences.gptLivePersonality != stored else { return }
        objectWillChange.send()
        preferences.gptLivePersonality = stored
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
    }

    /// The host text the live modes hold between a call's start and close,
    /// by field.
    var liveVoiceHostContextForTesting: [String] {
        [
            geminiLiveMemoryContext != nil ? "geminiMemory" : nil,
            geminiLivePersonality != nil ? "geminiPersona" : nil,
            gptLiveMemoryContext != nil ? "gptMemory" : nil,
            gptLivePersonality != nil ? "gptPersona" : nil,
            grokLiveMemoryContext != nil ? "grokMemory" : nil,
            grokLivePersonality != nil ? "grokPersona" : nil,
            localLivePersonality != nil ? "localPersona" : nil,
        ].compactMap { $0 }
    }

    /// Fills every live mode's host text, as a call's start would.
    func installLiveVoiceHostContextForTesting() {
        let memory = GeminiLiveMemoryContext(text: "memory", canRecall: false)
        geminiLiveMemoryContext = memory
        geminiLivePersonality = "persona"
        gptLiveMemoryContext = memory
        gptLivePersonality = "persona"
        grokLiveMemoryContext = memory
        grokLivePersonality = "persona"
    }

    /// Local Live's SOUL.md, as an agent-mode call's start would read it.
    func installLocalLivePersonaForTesting(_ persona: String = "persona") {
        localLivePersonality = persona
    }

    /// GPT-Live's host routes for `profile` (see makeLiveTokenClient).
    func makeGPTLiveClient(profile: @escaping @MainActor () -> String) -> GPTLiveClient {
        GPTLiveClient(profile: profile, billing: { [weak self] in
            // Never a metered path without an AppState to say the user chose it.
            self?.gptLiveCallBilling ?? .subscription
        }, pinnedRequest: { [weak self] in
            let bridge = self?.callBridge
            return { path, method, body, timeout in
                guard let bridge else { throw DashboardTicketBridgeError.notReady }
                return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: timeout)
            }
        }, request: { [weak self] path, method, body, timeout in
            // The call's own dashboard's, which may not be the one on screen.
            guard let self, let bridge = self.callBridge else { throw DashboardTicketBridgeError.notReady }
            guard method == "POST", body?["briefing"] != nil else {
                return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: timeout)
            }
            let revision = self.gptLiveMemoryRevision
            guard let binding = GPTLiveAutomaticMemoryBinding(self) else { throw CancellationError() }
            return try await bridge.requestJSON(path: path, method: method, body: body,
                                                timeoutMilliseconds: timeout, readsOnly: false,
                                                beforeSend: { [weak self] in
                try Task.checkCancellation()
                guard let self, binding.matchesOffer(self) else { throw CancellationError() }
                guard self.gptLiveMemoryRevision == revision else { throw GPTLiveSession.UnsentBriefingChanged() }
            })
        })
    }

    /// Whether a GPT-Live conversation is running, without creating one.
    var isGPTLiveActive: Bool {
        gptLiveControllerCreated && gptLiveController.isActive
    }

    /// The phone's GPT-Live briefing: Conduit's rules, persona and memory,
    /// then this call's own blocks. One builder for the session request and
    /// the context a host that doesn't take briefings gets, so both fit the
    /// plugin's size limit the same way.
    func gptLiveBriefing(dialect: GPTLiveProtocol.Dialect? = nil) -> String {
        gptLiveBriefingParts(dialect: dialect).text
    }

    // Keep the part after memory separate at construction. Never find its
    // boundary by parsing model-facing text, which can itself contain tags.
    func gptLiveBriefingParts(dialect: GPTLiveProtocol.Dialect? = nil) -> (text: String, closing: String) {
        let resolvedDialect = dialect ?? (gptLiveCallBilling.isMetered ? .ga : .frameless)
        let tail = (liveVoiceResumeContext?.summaryInstructionBlock ?? "")
                + liveHermesCallInstructions(delegation: true)
                + liveAskedQuestionsInstructions()
                + livePresentedConfirmsInstructions(mode: .gptLive)
                + liveVoiceThreadInstructions(delegation: true) + phoneVoiceSettingHint(for: .gptLive)
                + hermesCallsInstructions(delegation: true)
                // GA events (API-key calls AND Codex's GA endpoint on the
                // ChatGPT plan) carry no delegation text, so a marker could
                // never match there (Tools and consent in calls).
                + (resolvedDialect == .ga ? "" : VoiceHostTool.gptLiveRules(voiceBackgroundJobSupervisor.hostTools))
                + VoiceHostTool.contextBlock(voiceBackgroundJobSupervisor.hostContext)
                + GPTLiveConversationController.jobApprovalRule
                + (gptLiveWebLookUps ? GPTLiveConversationController.webLookUpRule : "")
                + LiveVoiceStyle.askFirstInstructions(on: voiceBackgroundJobSupervisor.asksBeforeSending)
                + liveCallStyle.instructions
                + (voiceBackgroundJobSupervisor.liveThread != nil
                    ? "\n[When Conduit says it will handle a question in the chat this call is attached to, do not delegate its answer as a chat message or say it was sent before Conduit confirms. If Conduit reports no clear choice, ask again.]"
                    : "")
        let vocabulary = DictationVocabulary.liveCallNote()
        let language = LiveVoiceLanguage.current
        let text = GPTLiveConversationController.briefing(
            memory: callVoicePreferences.gptLiveMemory == true ? gptLiveMemoryContext : nil,
            personality: gptLivePersonality,
            answerLength: liveCallStyle.answerLength,
            language: language, vocabulary: vocabulary, followedBy: tail
        )
        return (text, tail + vocabulary + LiveVoiceLanguage.rule(language: language))
    }

    /// Opens GPT-Live instead of the other voice modes, which (with Read
    /// Aloud) are closed first so they never share the audio session.
    @discardableResult
    func openGPTLiveConversation(attachingTo thread: VoiceThreadTarget? = nil, initialCaptureAuthorization: WidgetInitialCaptureAuthorization? = nil) -> Bool {
        guard isConnected else { return false }
        messageReadAloudController.stop()
        if showVoiceSheet { closeVoiceConversation() }
        stopQwenLiveConversation()
        stopGeminiLiveConversation()
        stopGrokLiveConversation()
        stopLocalLiveConversation()
        showSidebar = false
        if minimisedLiveVoice == .gptLive { minimisedLiveVoice = nil }
        showGPTLiveSheet = true
        if !gptLiveController.isActive {
            gptLiveController.installInitialWidgetCaptureAuthorization(initialCaptureAuthorization)
            // An ended call's jobs go back first (the modes stopped above may
            // have just ended one off its profile).
            handBackEndedCallJobsNow()
            // A new call is attached to the chat it was started from; a
            // running one keeps what it had.
            voiceBackgroundJobSupervisor.attachLiveThread(thread)
            beginVoiceCallRecording(engine: .gptLive)
            syncLiveCallReadsReplies(starting: .gptLive)
            CarPlayVoiceCoordinator.shared.conversationStartingOnPhone(in: self)
            let waited = liveCallOpens(.gptLive)
            Task {
                // Not if it was called off on its waiting screen meanwhile.
                guard !waited || waitedCallStarts(.gptLive) else { return }
                await gptLiveController.start()
            }
        }
        return true
    }

    /// Starts GPT-Live for the CarPlay surface. CarPlay presents it, so no
    /// phone sheet opens; the other voice modes and read aloud stop first,
    /// as on the phone.
    func startGPTLiveForCarPlay(attachingTo thread: VoiceThreadTarget? = nil) async {
        guard isConnected else { return }
        messageReadAloudController.stop()
        if showVoiceSheet || voiceConversationController.hasLiveVoiceSession { closeVoiceConversation() }
        stopQwenLiveConversation()
        stopGeminiLiveConversation()
        stopGrokLiveConversation()
        stopLocalLiveConversation()
        guard !gptLiveController.isActive else { return }
        handBackEndedCallJobsNow()
        // A call started from CarPlay's chat list is attached to that chat,
        // as one started from a chat on the phone is.
        // With no chat, a long chat's call takes its home here (notifier issue 1247).
        voiceBackgroundJobSupervisor.attachLiveThread(thread)
        beginVoiceCallRecording(engine: .gptLive)
        syncLiveCallReadsReplies(starting: .gptLive)
        await gptLiveController.start()
        syncLiveCallReadsReplies()
    }

    /// CarPlay went away. A GPT-Live call only CarPlay was presenting ends;
    /// one the phone's sheet or minimised bar shows keeps going. A call that already failed
    /// drops its memory and persona too: nothing presents it, so nothing
    /// would close it.
    func releaseCarPlayGPTLive() {
        // A call that kept its profile across a switch gives its jobs back.
        defer { callEndedOffItsProfile() }
        guard !(isSceneActive && (showGPTLiveSheet || minimisedLiveVoice == .gptLive)) else { return }
        if isGPTLiveActive {
            closeGPTLiveConversation()
        } else {
            // Its work lets go of the call too (#449).
            finishHermesCallbacks(engine: .gptLive)
            dropGPTLiveHostContext()
            if voiceCallRecorder?.engine == .gptLive { finishVoiceCallRecording() }
            // A minimised call that failed has nothing left to show.
            if minimisedLiveVoice == .gptLive { minimisedLiveVoice = nil }
            syncLiveCallReadsReplies()
        }
    }

    func closeGPTLiveConversation() {
        // A call that kept its profile across a switch gives its jobs back.
        defer { callEndedOffItsProfile() }
        let stillAwaitingConsent = gptLiveControllerCreated && gptLiveController.awaitingConsent == .gptLive
        callOffWaitingCall(.gptLive)
        // Before the call stops, while its transcript still reads (#449).
        finishHermesCallbacks(engine: .gptLive)
        if gptLiveControllerCreated { gptLiveController.stop() }
        showGPTLiveSheet = false
        if minimisedLiveVoice == .gptLive { minimisedLiveVoice = nil }
        voiceBackgroundJobSupervisor.detachLiveThread()
        dropGPTLiveHostContext()
        syncLiveCallReadsReplies()
        if voiceCallRecorder?.engine == .gptLive { finishVoiceCallRecording() }
        clearConsentFallbackOnClose(for: .gptLive, stillAwaitingConsent: stillAwaitingConsent)
    }

    /// Personal text (the host's memory and persona) isn't kept around
    /// between conversations, nor once nothing presents one.
    private func dropGPTLiveHostContext() {
        gptLiveStartedBilling = nil
        invalidateGPTLiveMemorySetup()
        gptLiveWebLookUps = false
        gptLivePersonality = nil
    }

    /// Boundary teardown (disconnect, server/profile change, sign-out, or
    /// another voice mode taking over).
    func stopGPTLiveConversation() {
        // A call that kept its profile across a switch gives its jobs back.
        defer { callEndedOffItsProfile() }
        // A conversation that already failed with no sheet up has nothing
        // to close, but its host text still goes at the boundary.
        guard showGPTLiveSheet || minimisedLiveVoice == .gptLive || isGPTLiveActive else {
            dropGPTLiveHostContext()
            syncLiveCallReadsReplies()
            // Its recording still closes, so the call is saved, and its
            // work lets go of the call (#449).
            if voiceCallRecorder?.engine == .gptLive { finishVoiceCallRecording() }
            finishHermesCallbacks(engine: .gptLive)
            // Not while another mode's call runs: it may be attached.
            if !isLiveVoiceCallActive { voiceBackgroundJobSupervisor.detachLiveThread() }
            clearConsentFallbackOnClose(for: .gptLive, stillAwaitingConsent: false)
            return
        }
        releaseWaitingCall(.gptLive)
        closeGPTLiveConversation()
    }

    /// Grok Live through the host's SuperGrok sign-in: an opt-in, per-profile
    /// Voice mode (off by default), never on together with another live mode.
    var isGrokLiveEnabled: Bool {
        let preferences = loadVoiceProfilePreferences(profile: activeProfile)
        return preferences.grokLiveEnabled && !preferences.qwenLiveEnabled && !preferences.geminiLiveEnabled && !preferences.gptLiveEnabled
    }
}
