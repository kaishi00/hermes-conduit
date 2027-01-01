//
//  AppState+LocalLive.swift
//  Conduit
//
//  Local Live: its agent and persona, its settings, its client, and
//  opening and closing a call, CarPlay included. Moved out of
//  AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Local Live

    /// The same for `profile`, which a call from Hermes and the voice start
    /// it asks for both read, so they pick the same voice.
    func usesLocalLiveAgent(profile: String) -> Bool {
        loadVoiceProfilePreferences(profile: profile).localLiveAgent
    }

    func setLocalLiveAgent(_ agent: Bool) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        guard preferences.localLiveAgent != agent else { return }
        objectWillChange.send()
        preferences.localLiveAgent = agent
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
        // A running call keeps its mode until it next connects: a new call,
        // or a reconnect after the socket drops, picks this up.
        if showLocalLiveSheet || minimisedLiveVoice == .localLive || isLocalLiveActive {
            syncLiveCallReadsReplies()
        }
        CarPlayVoiceCoordinator.shared.voiceModeChanged(in: self)
    }

    /// A starting call's claim on the persona; any earlier claim goes stale.
    func claimLocalLivePersonaLookup() -> Int {
        localLivePersonaLookup &+= 1
        return localLivePersonaLookup
    }

    /// Resolves Local Live availability and persona once per call start.
    /// Claims `localLivePersonaLookup` ONCE before `availabilityAsCallSpeaker`
    /// so a teardown (`dropLocalLivePersonality()`) invalidates both the
    /// initial check and any workspace-fallback retry.
    func resolveLocalLiveAvailability(
        status: @MainActor () async throws -> SpeechServerVoiceStatus,
        personality: @MainActor () async -> String?,
        webSearchAvailable: @MainActor () async -> Bool,
        prepareHostTools: @MainActor () async -> Void
    ) async throws -> GeminiLiveAvailability {
        // The call's claim on the persona, taken once before any wait or
        // fallback retry: a newer call's start or any teardown bumps the count,
        // and a stale claim then stores and clears nothing. A lookup that
        // outlives a profile switch is dropped too, so another profile's
        // SOUL.md never reaches this call.
        let lookup = claimLocalLivePersonaLookup()
        return try await availabilityAsCallSpeaker({ _ in true }) { [weak self] in
            guard let self else { throw LocalLiveClientError.socketUnavailable }
            let profile = self.voiceCallProfile
            let currentStatus = try await status()
            if currentStatus.pluginOff, let remedy = currentStatus.reason, !remedy.isEmpty {
                throw LocalLiveClientError.pluginOff(remedy)
            }
            if let reason = LocalLiveClient.unavailableReason(currentStatus) {
                throw LocalLiveClientError.unavailable(reason)
            }
            // A previous status request can outlive hangup. Starting its
            // preparation would clear the next call's selected Canvas.
            if self.callRunsLocalLiveAgent, self.localLivePersonaLookup == lookup {
                // The phone's own tools (calendar, reminders, alarms,
                // maps, health, location) the user lets Local Live use.
                async let hostTools: Void = prepareHostTools()
                async let fetchedPersonality = self.callVoicePreferences.localLivePersonality == true ? personality() : nil
                // Off only when the user turned web lookups off.
                let webLookUps: Bool
                if (self.callVoicePreferences.geminiLiveSearch ?? .automatic) != .off {
                    webLookUps = await webSearchAvailable()
                } else {
                    webLookUps = false
                }
                let persona = await fetchedPersonality
                if self.localLivePersonaLookup == lookup {
                    self.localLiveWebLookUps = webLookUps
                    self.localLivePersonality = self.voiceCallProfile == profile ? persona : nil
                }
                await hostTools
            } else if self.localLivePersonaLookup == lookup {
                self.localLivePersonality = nil
            }
            return .available(model: currentStatus.modelName)
        }
    }

    /// Personal text goes, and any lookup still running is dropped.
    private func dropLocalLivePersonality() {
        localLiveCanvas.finish()
        localLivePersonality = nil
        localLiveVideoSupported = false
        isLocalLiveVideoStreaming = false
        if localLiveVideoControllerCreated { localLiveVideoController.stop() }
        localLivePersonaLookup &+= 1
    }

    /// Whether Local Live's fast model speaks as the profile's SOUL.md
    /// persona (issue 583). Off until the user turns it on: it sends
    /// SOUL.md to the fast model's server, and a long one slows a small
    /// model's first words.
    var localLivePersonalityEnabled: Bool {
        loadVoiceProfilePreferences(profile: activeProfile).localLivePersonality ?? false
    }

    /// Applies from the next Local Live call.
    func setLocalLivePersonalityEnabled(_ enabled: Bool) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let stored: Bool? = enabled ? true : nil
        guard preferences.localLivePersonality != stored else { return }
        objectWillChange.send()
        preferences.localLivePersonality = stored
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
    }

    /// What an agent-mode call gives the host's fast model: the live
    /// instructions and Grok Live's tools, run here, with the phone's own
    /// tools the user lets Local Live use. Nil outside agent mode.
    func localLiveAgentSetup() -> LocalLiveProtocol.AgentSetup? {
        guard callRunsLocalLiveAgent else { return nil }
        let supervisor = voiceBackgroundJobSupervisor
        var tail: String = LocalLiveProtocol.agentInstructions
        tail += GrokLiveProtocol.clockInstructions(now: Date(), timeZone: .current)
        tail += liveVoiceResumeContext?.instructionBlock ?? ""
        tail += liveHermesCallInstructions(delegation: false)
        tail += liveAskedQuestionsInstructions()
        tail += liveVoiceThreadInstructions(delegation: false)
        tail += phoneVoiceSettingHint(for: .localLive)
        tail += VoiceHostTool.functionToolsFirst(supervisor.hostTools)
        tail += VoiceHostTool.contextBlock(supervisor.hostContext)
        tail += LiveVoiceStyle.askFirstInstructions(on: supervisor.asksBeforeSending)
        tail += liveCallStyle.instructions
        let instructions = GeminiLiveConversationController.instructions(
            search: localLiveWebLookUps ? .hermes : .none,
            personality: localLivePersonality,
            answerLength: liveCallStyle.answerLength,
            acknowledgesOnceStarted: true,
            followedBy: tail
        )
        let functions = GeminiLiveToolBridge.declarations(
            webSearch: localLiveWebLookUps,
            thread: supervisor.liveThread != nil,
            callback: onCallRuntime { supportsHermesCalls },
            waitsOn: liveHermesCall?.kind,
            chats: true,
            jobApprovals: true,
            photos: CameraCapture.isAvailable
        ) + VoiceHostTool.declarations(supervisor.hostTools)
        guard localLiveCanvas.attached else {
            return LocalLiveProtocol.AgentSetup(instructions: instructions, functions: functions)
        }
        return .init(instructions: instructions + LocalLiveCanvas.instructions,
                     functions: functions + [LocalLiveCanvas.declaration])
    }

    func prepareLocalLiveCanvas() async {
        localLiveCanvas.reset()
        guard onCallRuntime({ notifierPlugin.reports("canvas-handoff-v1") }),
              let thread = voiceBackgroundJobSupervisor.liveThread, let bridge = callBridge else { return }
        let id = thread.storedSessionID ?? thread.runtimeSessionID
        let profile = thread.profile ?? voiceCallProfile
        let parameter = onCallRuntime { notifierPlugin.dashboardProfileParameter }
        localLiveCanvas.onContext = { [weak self] note in self?.activeLocalLiveSession?.sendAgentNote(note) }
        // The final preview may outlive liveThread. Keep the original bridge,
        // dashboard, session and profile, and stop on a connection change.
        let boundRequest: LocalLiveCanvas.Request = { [weak self] path, body in
            guard self?.callBridge === bridge else {
                throw URLError(.cancelled)
            }
            return try await bridge.requestJSON(
                path: DashboardPath.withProfile(path, profile:profile, parameter:parameter),
                method: body == nil ? "GET" : "POST", body:body, timeoutMilliseconds:5000)
        }
        await localLiveCanvas.attach(sessionID: id, finishRequest: boundRequest) { [weak self] path, body in
            guard let current = self?.voiceBackgroundJobSupervisor.liveThread,
                  current.isSameConversation(as: thread) else { throw URLError(.cancelled) }
            return try await boundRequest(path, body)
        }
    }

    /// Look up the exact persisted row, using the same bounded history pages
    /// as Load earlier. Leave the call open on a miss or a failed read.
    func showLiveCanvasMessage(_ messageID: Int) async -> CanvasMessageOutcome {
        guard messageID > 0 else { return .missing }
        guard let thread = voiceBackgroundJobSupervisor.liveThread else { return .interrupted }
        let chat = shownChat
        let transition = chatViewportTransitionGeneration
        let scene = sceneLifecycleGeneration
        let attachment = localLiveCanvas.generation
        let selection = localLiveCanvas.selected
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))

        func stillSeeking() -> Bool {
            !Task.isCancelled && ContinuousClock.now < deadline &&
                isSceneActive && sceneLifecycleGeneration == scene && showLocalLiveSheet &&
                localLiveCanvas.generation == attachment && localLiveCanvas.selected == selection &&
                localLiveCanvas.selectedLink == .message(messageID) &&
                shownChat === chat && chatViewportTransitionGeneration == transition &&
                thread.isSameConversation(as: voiceBackgroundJobSupervisor.liveThread) &&
                isOpenChat(thread) && callProfileOffScreen == nil && activeRoomSurface == nil
        }

        while stillSeeking() {
            if let row = messages.first(where: { $0.rowId == messageID }) {
                pendingQuotedReplyJump = QuotedReplyJump(messageID: row.id)
                showLocalLiveSheet = false
                return .found
            }
            guard canLoadEarlierMessagesForActiveConversation,
                  let window = persistedTranscriptWindow else { return .missing }
            if window.isLoadingEarlier {
                // A manual or automatic page read already owns this offset.
                try? await Task.sleep(for: .milliseconds(80))
                continue
            }
            // A stale read can return .failed too. Check the caller first,
            // then continue only if the page (even a duplicate) advanced.
            let page = await loadEarlierPage()
            guard stillSeeking() else { return .interrupted }
            guard page != .failed,
                  let next = persistedTranscriptWindow, next.nextOffset > window.nextOffset else { return .missing }
        }
        return .interrupted
    }

    func setLocalLiveEnabled(_ enabled: Bool) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let othersOn = preferences.qwenLiveEnabled || preferences.geminiLiveEnabled || preferences.gptLiveEnabled || preferences.grokLiveEnabled
        guard preferences.localLiveEnabled != enabled || (enabled && othersOn) else { return }
        objectWillChange.send()
        preferences.localLiveEnabled = enabled
        // One live voice engine per profile: turning Local Live on turns the others off.
        if enabled {
            preferences.qwenLiveEnabled = false
            preferences.geminiLiveEnabled = false
            preferences.gptLiveEnabled = false
            preferences.grokLiveEnabled = false
        }
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
        if enabled {
            // A running Classic call stays: the car follows it (#1378). A
            // push to talk screen still waiting for its first press has no
            // session for the car to follow, so it closes (#1935).
            if showVoiceSheet, voiceConversationController.isPushToTalkActive,
               !voiceConversationController.hasConversationSession {
                closeVoiceConversation()
            }
            closeQwenLiveConversation()
            closeGeminiLiveConversation()
            closeGPTLiveConversation()
            closeGrokLiveConversation()
        } else {
            closeLocalLiveConversation()
        }
        CarPlayVoiceCoordinator.shared.voiceModeChanged(in: self)
    }

    /// Local Live's host routes for `profile` (see makeLiveTokenClient).
    func makeLocalLiveClient(profile: @escaping @MainActor () -> String) -> LocalLiveClient {
        LocalLiveClient(profile: profile, profileParameter: { [weak self] in
            self?.onCallRuntime { self?.notifierPlugin.dashboardProfileParameter } ?? "profile"
        }, dashboardBaseURL: { [weak self] in
            self?.callConnection?.baseUrl
        }, request: { [weak self] path, method, body, timeout in
            guard let bridge = self?.callBridge else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: timeout)
        }, mintTicket: { [weak self] in
            guard let bridge = self?.callBridge else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.mintTicket()
        }, socketRequest: { [weak self] path, queryItems in
            guard let bridge = self?.callBridge, let connection = self?.callConnection else {
                throw DashboardTicketBridgeError.notReady
            }
            let url = try ConnectionURLPolicy.webSocketURL(baseURL: connection.baseUrl, path: path, queryItems: queryItems)
            // Behind Cloudflare Access the upgrade needs the service-token
            // headers, like the speech stream's. The authorizer then adds the
            // dashboard's own session cookies (cookie mode), as for Grok's relay.
            let request = URLRequest(url: url).applyingProxyHeaders(cloudflare: bridge.cloudflareAccess)
            return try await bridge.requestAuthorizer.authorizeUpgrade(request)
        })
    }

    private var localLiveVideoScope: HermesVoiceConfigurationService.VideoScope? {
        guard let callBridge else { return nil }
        return .init(bridge: ObjectIdentifier(callBridge), profile: voiceCallSpeakerProfile)
    }

    func observeLocalLiveVideo(_ session: LocalLiveSession, client: LocalLiveClient) {
        session.supportsVideo = { [weak self, weak session] in
            guard let self, let session, self.activeLocalLiveSession === session else { return false }
            return self.localLiveVideoSupported
        }
        session.prepareVideoConnection = { await client.prepareVideoConnection() }
        session.readVideoPermission = { [weak self] in
            guard let scope = self?.localLiveVideoScope,
                  HermesVoiceConfigurationService.videoWrites[scope] == nil else { return false }
            let allowed = await client.videoPermission()
            return allowed && self?.localLiveVideoScope == scope && HermesVoiceConfigurationService.videoWrites[scope] == nil
        }
        session.onVideoPermission = { [weak self, weak session] allowed in
            guard let self, let session, self.activeLocalLiveSession === session else { return }
            let stopped = !allowed && session.isReady && self.isLocalLiveVideoStreaming
            self.localLiveVideoSupported = allowed
            if stopped {
                self.showNotice(AppLocalization.string("Live video stopped. Check video access before sharing again.", table: .voice), systemImage: "video.slash")
            }
            self.localLiveController.syncPictureSupport()
        }
        localLiveVideoChanges = HermesVoiceConfigurationService.videoChanged.sink { [weak self, weak session] scope in
            guard self?.localLiveVideoScope == scope else { return }
            session?.refreshVideoPermission()
        }
    }

    /// Whether a Local Live call is running, without creating one.
    var isLocalLiveActive: Bool {
        localLiveControllerCreated && localLiveController.isActive
    }

    /// Opens Local Live instead of the other voice modes, which (with Read
    /// Aloud) are closed first so they never share the audio session.
    @discardableResult
    func openLocalLiveConversation(attachingTo thread: VoiceThreadTarget? = nil, initialCaptureAuthorization: WidgetInitialCaptureAuthorization? = nil) -> Bool {
        guard isConnected else { return false }
        messageReadAloudController.stop()
        if showVoiceSheet { closeVoiceConversation() }
        stopQwenLiveConversation()
        stopGeminiLiveConversation()
        stopGPTLiveConversation()
        stopGrokLiveConversation()
        showSidebar = false
        if minimisedLiveVoice == .localLive { minimisedLiveVoice = nil }
        showLocalLiveSheet = true
        if !localLiveController.isActive {
            localLiveController.installInitialWidgetCaptureAuthorization(initialCaptureAuthorization)
            // An ended call's jobs go back first (the modes stopped above may
            // have just ended one off its profile).
            handBackEndedCallJobsNow()
            // A new call is attached to the chat it was started from; a
            // running one keeps what it had.
            voiceBackgroundJobSupervisor.attachLiveThread(thread, receivesProgressNotes: true)
            localLiveTurns.reset()
            localLiveOwnChat = nil
            beginVoiceCallRecording(engine: .localLive)
            syncLiveCallReadsReplies(starting: .localLive)
            CarPlayVoiceCoordinator.shared.conversationStartingOnPhone(in: self)
            let waited = liveCallOpens(.localLive)
            Task {
                // Not if it was called off on its waiting screen meanwhile.
                guard !waited || waitedCallStarts(.localLive) else { return }
                await localLiveController.start()
            }
        }
        return true
    }

    /// Starts Local Live for the CarPlay surface. CarPlay presents it, so no
    /// phone sheet opens; the other voice modes and read aloud stop first,
    /// as on the phone.
    func startLocalLiveForCarPlay(attachingTo thread: VoiceThreadTarget? = nil) async {
        guard isConnected else { return }
        messageReadAloudController.stop()
        if showVoiceSheet || voiceConversationController.hasLiveVoiceSession { closeVoiceConversation() }
        stopQwenLiveConversation()
        stopGeminiLiveConversation()
        stopGPTLiveConversation()
        stopGrokLiveConversation()
        guard !localLiveController.isActive else { return }
        handBackEndedCallJobsNow()
        // A call started from CarPlay's chat list is attached to that chat,
        // as one started from a chat on the phone is.
        // With no chat, a long chat's call takes its home here (notifier issue 1247).
        voiceBackgroundJobSupervisor.attachLiveThread(thread, receivesProgressNotes: true)
        localLiveTurns.reset()
        localLiveOwnChat = nil
        beginVoiceCallRecording(engine: .localLive)
        syncLiveCallReadsReplies(starting: .localLive)
        await localLiveController.start()
        syncLiveCallReadsReplies()
    }

    /// CarPlay went away. A Local Live call only CarPlay was presenting
    /// ends; one the phone's sheet or minimised bar shows keeps going.
    func releaseCarPlayLocalLive() {
        // A call that kept its profile across a switch gives its jobs back.
        defer { callEndedOffItsProfile() }
        guard !(isSceneActive && (showLocalLiveSheet || minimisedLiveVoice == .localLive)) else { return }
        if isLocalLiveActive {
            closeLocalLiveConversation()
        } else {
            // Its work lets go of the call too (#449), and no turn of it
            // runs on.
            finishHermesCallbacks(engine: .localLive)
            if localLiveControllerCreated { localLiveTurns.reset() }
            localLiveOwnChat = nil
            // Personal text goes with the call it was fetched for.
            dropLocalLivePersonality()
            if voiceCallRecorder?.engine == .localLive { finishVoiceCallRecording() }
            // A minimised call that failed has nothing left to show.
            if minimisedLiveVoice == .localLive { minimisedLiveVoice = nil }
            syncLiveCallReadsReplies()
        }
    }

    func closeLocalLiveConversation() {
        // A call that kept its profile across a switch gives its jobs back.
        defer { callEndedOffItsProfile() }
        callOffWaitingCall(.localLive)
        // Before the call stops, while its transcript still reads (#449).
        finishHermesCallbacks(engine: .localLive)
        if localLiveControllerCreated {
            localLiveController.stop()
            localLiveTurns.reset()
        }
        localLiveOwnChat = nil
        dropLocalLivePersonality()
        showLocalLiveSheet = false
        if minimisedLiveVoice == .localLive { minimisedLiveVoice = nil }
        voiceBackgroundJobSupervisor.detachLiveThread()
        syncLiveCallReadsReplies()
        if voiceCallRecorder?.engine == .localLive { finishVoiceCallRecording() }
        if consentFallbackStartsMutedEngine == .localLive { consentFallbackStartsMutedEngine = nil }
    }

    /// Boundary teardown (disconnect, server/profile change, sign-out, or
    /// another voice mode taking over).
    func stopLocalLiveConversation() {
        // A call that kept its profile across a switch gives its jobs back.
        defer { callEndedOffItsProfile() }
        guard showLocalLiveSheet || minimisedLiveVoice == .localLive || isLocalLiveActive else {
            // Personal text goes at the boundary even with no call up.
            dropLocalLivePersonality()
            syncLiveCallReadsReplies()
            // Its recording still closes, so the call is saved.
            if voiceCallRecorder?.engine == .localLive { finishVoiceCallRecording() }
            finishHermesCallbacks(engine: .localLive)
            // Not while another mode's call runs: it may be attached.
            if !isLiveVoiceCallActive { voiceBackgroundJobSupervisor.detachLiveThread() }
            if consentFallbackStartsMutedEngine == .localLive { consentFallbackStartsMutedEngine = nil }
            return
        }
        releaseWaitingCall(.localLive)
        closeLocalLiveConversation()
    }

    /// Where the voice jobs' ledger is kept for this dashboard and profile
    /// (M5b): a relaunch follows the jobs a call left running. The profile
    /// is the one voice runs on: a live call's own while it goes on across
    /// a switch (all-live stage 2).
    var voiceJobLedgerKey: String {
        "conduit.voiceJobLedger.\(voiceCallDashboardID?.uuidString ?? "none").\(voiceCallProfile)"
    }
}
