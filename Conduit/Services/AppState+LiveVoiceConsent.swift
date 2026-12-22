//
//  AppState+LiveVoiceConsent.swift
//  Conduit
//
//  Asks once per provider before Gemini Live, Qwen Live, GPT-Live or Grok
//  Live send the user's voice to Google, Alibaba Cloud, OpenAI or xAI
//  (#827, App Review 5.1.2(i)).
//  The live controllers check before every call; the call screen asks when
//  the phone shows the call, and the phone's own sheet asks after a CarPlay
//  or Watch call stopped on it.
//

import Foundation

extension AppState {
    /// The mode itself while its provider still needs the user's OK, nil
    /// once a call may connect. A call the phone isn't showing leaves the
    /// question for the phone's consent sheet; one it shows asks in place.
    func requestLiveVoiceConsentIfMissing(_ mode: LiveVoiceModeName) -> LiveVoiceModeName? {
        guard let missing = LiveVoiceProviderConsent.missing(mode) else { return nil }
        if !isLiveVoiceSheetShown(mode) {
            liveVoiceConsentRequest = missing
        } else if liveVoiceConsentRequest == missing {
            // The call screen asks now: one question, not two.
            liveVoiceConsentRequest = nil
        }
        return missing
    }

    /// The user allowed (or took back) the mode's provider hearing them.
    /// Taking it back also hangs up that mode's running call on the phone,
    /// and ends the Watch's on the phone side (`consentWithdrawn`).
    func setLiveVoiceConsent(_ granted: Bool, for mode: LiveVoiceModeName) {
        LiveVoiceProviderConsent.setGranted(granted, for: mode)
        if granted {
            if liveVoiceConsentRequest == mode { liveVoiceConsentRequest = nil }
            if voiceModeConsentFallback?.awaitingMode == mode { voiceModeConsentFallback = nil }
            return
        }
        switch mode {
        case .geminiLive: if isGeminiLiveActive { closeGeminiLiveConversation() }
        case .qwenLive: if isQwenLiveActive { closeQwenLiveConversation() }
        case .gptLive: if isGPTLiveActive { closeGPTLiveConversation() }
        case .grokLive: if isGrokLiveActive { closeGrokLiveConversation() }
        case .localLive: break
        }
        WatchVoiceLink.shared.direct.consentWithdrawn(for: mode)
    }

    /// The user tapped "Not Now" on a live call screen's provider consent
    /// question (#5185). When they arrived here by switching from another mode
    /// during a call, return to that mode in the same chat instead of ending
    /// the whole call; otherwise (a fresh call started directly in this mode)
    /// hang up as End does.
    func declineLiveVoiceConsent(for mode: LiveVoiceModeName) async {
        guard !isSwitchingVoiceMode else { return }
        if let fallback = voiceModeConsentFallback,
           fallback.awaitingMode == mode,
           fallback.profile == activeProfile,
           fallback.dashboardID == activeDashboardID {
            voiceModeConsentFallback = nil
            await switchVoiceMode(
                to: fallback.choice,
                handsFreeLocalLive: fallback.handsFreeLocalLive,
                startsMuted: fallback.microphoneMuted
            )
            return
        }
        // If a same-dashboard profile switch occurred while consent was pending,
        // restore the departing profile's saved mode under the same guards as Close.
        clearConsentFallbackOnClose(for: mode, stillAwaitingConsent: true)
        closeLiveVoiceConversation(mode.voiceCallEngine)
    }

    /// Clears a pending consent fallback when `mode`'s call closes or is torn
    /// down outside a mode switch. If the sheet was dismissed while still
    /// awaiting consent (e.g. header Close or swipe down) and nothing else has
    /// changed the saved mode since, restore the prior saved mode preference so
    /// future calls aren't stranded on an unconsented provider.
    func clearConsentFallbackOnClose(for mode: LiveVoiceModeName, stillAwaitingConsent: Bool) {
        if consentFallbackStartsMutedEngine == mode.voiceCallEngine {
            consentFallbackStartsMutedEngine = nil
        }
        guard !isSwitchingVoiceMode,
              let fallback = voiceModeConsentFallback,
              fallback.awaitingMode == mode else { return }
        voiceModeConsentFallback = nil
        guard stillAwaitingConsent,
              fallback.dashboardID == activeDashboardID,
              configuredLiveVoiceEngine(profile: fallback.profile) == mode.voiceCallEngine else { return }
        restoreConsentFallbackPreference(fallback)
    }

    /// Whether a live call starting on `engine` should start with its
    /// microphone muted: a CallKit-muted incoming/Siri call, or a muted live
    /// call returning after declining another provider's consent (#5185).
    func consumeLiveCallStartsMuted(for engine: VoiceCallEngine) -> Bool {
        let restoredMute = consentFallbackStartsMutedEngine == engine
        if restoredMute { consentFallbackStartsMutedEngine = nil }
        return hermesCallStartsMuted || restoredMute
    }

    /// Whether `engine`'s live controller currently has its microphone muted,
    /// without lazily creating controllers that haven't been used yet.
    func isLiveVoiceMicrophoneMuted(_ engine: VoiceCallEngine) -> Bool {
        switch engine {
        case .geminiLive: return geminiLiveControllerCreated && geminiLiveController.isMicrophoneMuted
        case .qwenLive: return qwenLiveControllerCreated && qwenLiveController.isMicrophoneMuted
        case .gptLive: return gptLiveControllerCreated && gptLiveController.isMicrophoneMuted
        case .grokLive: return grokLiveControllerCreated && grokLiveController.isMicrophoneMuted
        case .localLive: return localLiveControllerCreated && localLiveController.isMicrophoneMuted
        }
    }

    /// Restores the saved voice mode flags from `fallback` without closing
    /// other active calls (safe to invoke from inside a close/teardown path).
    private func restoreConsentFallbackPreference(_ fallback: VoiceModeConsentFallback) {
        var preferences = loadVoiceProfilePreferences(profile: fallback.profile)
        preferences.geminiLiveEnabled = false
        preferences.qwenLiveEnabled = false
        preferences.gptLiveEnabled = false
        preferences.grokLiveEnabled = false
        preferences.localLiveEnabled = false
        if fallback.handsFreeLocalLive {
            preferences.localLiveEnabled = true
            preferences.localLiveAgent = false
        } else {
            switch fallback.choice {
            case .classic: break
            case .gemini: preferences.geminiLiveEnabled = true
            case .qwen: preferences.qwenLiveEnabled = true
            case .gpt: preferences.gptLiveEnabled = true
            case .grok: preferences.grokLiveEnabled = true
            case .local:
                preferences.localLiveEnabled = true
                preferences.localLiveAgent = true
            }
        }
        if fallback.profile == activeProfile {
            objectWillChange.send()
        }
        saveVoiceProfilePreferences(preferences, profile: fallback.profile)
        if fallback.profile == activeProfile {
            CarPlayVoiceCoordinator.shared.voiceModeChanged(in: self)
        }
    }

    /// The provider whose consent `engine`'s controller is currently stopped
    /// on, without lazily creating controllers that haven't been used yet.
    func awaitingConsent(for engine: VoiceCallEngine) -> LiveVoiceModeName? {
        switch engine {
        case .geminiLive: return geminiLiveControllerCreated ? geminiLiveController.awaitingConsent : nil
        case .qwenLive: return qwenLiveControllerCreated ? qwenLiveController.awaitingConsent : nil
        case .gptLive: return gptLiveControllerCreated ? gptLiveController.awaitingConsent : nil
        case .grokLive: return grokLiveControllerCreated ? grokLiveController.awaitingConsent : nil
        case .localLive: return nil
        }
    }

    func isLiveVoiceSheetShown(_ mode: LiveVoiceModeName) -> Bool {
        switch mode {
        case .geminiLive: return showGeminiLiveSheet
        case .qwenLive: return showQwenLiveSheet
        case .gptLive: return showGPTLiveSheet
        case .grokLive: return showGrokLiveSheet
        case .localLive: return showLocalLiveSheet
        }
    }
}
