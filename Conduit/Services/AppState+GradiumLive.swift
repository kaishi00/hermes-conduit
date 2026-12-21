//
//  AppState+GradiumLive.swift
//  Conduit
//
//  Interpreter: its settings, its client, and opening and closing a call.
//

import SwiftUI
import Combine
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Interpreter

    func setGradiumLiveEnabled(_ enabled: Bool) {
        var preferences = loadVoiceProfilePreferences(profile: activeProfile)
        let othersOn = preferences.qwenLiveEnabled || preferences.geminiLiveEnabled
            || preferences.gptLiveEnabled || preferences.grokLiveEnabled || preferences.localLiveEnabled
        guard preferences.gradiumLiveEnabled != enabled || (enabled && othersOn) else { return }
        objectWillChange.send()
        preferences.gradiumLiveEnabled = enabled
        // One live voice engine per profile: turning Interpreter on turns
        // the others off.
        if enabled {
            preferences.qwenLiveEnabled = false
            preferences.geminiLiveEnabled = false
            preferences.gptLiveEnabled = false
            preferences.grokLiveEnabled = false
            preferences.localLiveEnabled = false
        }
        saveVoiceProfilePreferences(preferences, profile: activeProfile)
        if enabled {
            closeClassicConversationForLiveMode()
            closeQwenLiveConversation()
            closeGeminiLiveConversation()
            closeGPTLiveConversation()
            closeGrokLiveConversation()
            closeLocalLiveConversation()
        } else {
            closeGradiumLiveConversation()
        }
        CarPlayVoiceCoordinator.shared.voiceModeChanged(in: self)
    }

    /// Interpreter through the host's Gradium key: an opt-in, per-profile
    /// Voice mode (off by default), never on together with another live mode.
    var isGradiumLiveEnabled: Bool {
        let preferences = loadVoiceProfilePreferences(profile: activeProfile)
        return preferences.gradiumLiveEnabled && !preferences.qwenLiveEnabled && !preferences.geminiLiveEnabled
            && !preferences.gptLiveEnabled && !preferences.grokLiveEnabled && !preferences.localLiveEnabled
    }

    /// Interpreter's host routes for `profile` (see makeGrokLiveClient).
    func makeGradiumLiveClient(profile: @escaping @MainActor () -> String) -> GradiumLiveClient {
        GradiumLiveClient(profile: profile, profileParameter: { [weak self] in
            self?.onCallRuntime { self?.notifierPlugin.dashboardProfileParameter } ?? "profile"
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
            let request = URLRequest(url: url).applyingProxyHeaders(cloudflare: bridge.cloudflareAccess)
            return try await bridge.requestAuthorizer.authorizeUpgrade(request)
        })
    }

    /// Whether an Interpreter conversation is running, without creating one.
    var isGradiumLiveActive: Bool {
        gradiumLiveControllerCreated && gradiumLiveController.isActive
    }

    /// Opens Interpreter instead of the other voice modes, which (with
    /// Read Aloud) are closed first so they never share the audio session.
    @discardableResult
    func openGradiumLiveConversation(attachingTo thread: VoiceThreadTarget? = nil, initialCaptureAuthorization: WidgetCaptureAuthorization? = nil) -> Bool {
        guard isConnected else { return false }
        messageReadAloudController.stop()
        if showVoiceSheet { closeVoiceConversation() }
        stopQwenLiveConversation()
        stopGeminiLiveConversation()
        stopGPTLiveConversation()
        stopGrokLiveConversation()
        stopLocalLiveConversation()
        showSidebar = false
        if minimisedLiveVoice == .gradiumLive { minimisedLiveVoice = nil }
        showGradiumLiveSheet = true
        if !gradiumLiveController.isActive {
            gradiumLiveController.installInitialWidgetCaptureAuthorization(initialCaptureAuthorization)
            handBackEndedCallJobsNow()
            beginVoiceCallRecording(engine: .gradiumLive)
            let waited = liveCallOpens(.gradiumLive)
            Task {
                // Not if it was called off on its waiting screen meanwhile.
                guard !waited || waitedCallStarts(.gradiumLive) else { return }
                await gradiumLiveController.start()
            }
        }
        return true
    }

    /// Starts Interpreter for the CarPlay surface. CarPlay presents it, so
    /// no phone sheet opens; the other voice modes and read aloud stop
    /// first, as on the phone.
    func startGradiumLiveForCarPlay(attachingTo thread: VoiceThreadTarget? = nil) async {
        guard isConnected else { return }
        messageReadAloudController.stop()
        if showVoiceSheet || voiceConversationController.hasLiveVoiceSession { closeVoiceConversation() }
        stopQwenLiveConversation()
        stopGeminiLiveConversation()
        stopGPTLiveConversation()
        stopGrokLiveConversation()
        stopLocalLiveConversation()
        guard !gradiumLiveController.isActive else { return }
        handBackEndedCallJobsNow()
        // A call started from CarPlay's chat list is attached to that chat,
        // as one started from a chat on the phone is.
        voiceBackgroundJobSupervisor.attachLiveThread(thread)
        beginVoiceCallRecording(engine: .gradiumLive)
        await gradiumLiveController.start()
    }

    /// CarPlay went away. An Interpreter call only CarPlay was presenting
    /// ends; one the phone's sheet or minimised bar shows keeps going.
    func releaseCarPlayGradiumLive() {
        // A call that kept its profile across a switch gives its jobs back.
        defer { callEndedOffItsProfile() }
        guard !(isSceneActive && (showGradiumLiveSheet || minimisedLiveVoice == .gradiumLive)) else { return }
        if isGradiumLiveActive {
            closeGradiumLiveConversation()
        } else {
            finishHermesCallbacks(engine: .gradiumLive)
            voiceBackgroundJobSupervisor.liveCallReadsReplies = false
            if voiceCallRecorder?.engine == .gradiumLive { finishVoiceCallRecording() }
            if minimisedLiveVoice == .gradiumLive { minimisedLiveVoice = nil }
        }
    }

    func closeGradiumLiveConversation() {
        // A call that kept its profile across a switch gives its jobs back.
        defer { callEndedOffItsProfile() }
        callOffWaitingCall(.gradiumLive)
        finishHermesCallbacks(engine: .gradiumLive)
        if gradiumLiveControllerCreated { gradiumLiveController.stop() }
        showGradiumLiveSheet = false
        if minimisedLiveVoice == .gradiumLive { minimisedLiveVoice = nil }
        voiceBackgroundJobSupervisor.detachLiveThread()
        voiceBackgroundJobSupervisor.liveCallReadsReplies = false
        if voiceCallRecorder?.engine == .gradiumLive { finishVoiceCallRecording() }
    }

    /// Boundary teardown (disconnect, server/profile change, sign-out, or
    /// another voice mode taking over).
    func stopGradiumLiveConversation() {
        // A call that kept its profile across a switch gives its jobs back.
        defer { callEndedOffItsProfile() }
        guard showGradiumLiveSheet || minimisedLiveVoice == .gradiumLive || isGradiumLiveActive else {
            voiceBackgroundJobSupervisor.liveCallReadsReplies = false
            if voiceCallRecorder?.engine == .gradiumLive { finishVoiceCallRecording() }
            finishHermesCallbacks(engine: .gradiumLive)
            // Not while another mode's call runs: it may be attached.
            if !isLiveVoiceCallActive { voiceBackgroundJobSupervisor.detachLiveThread() }
            return
        }
        releaseWaitingCall(.gradiumLive)
        closeGradiumLiveConversation()
    }
}
