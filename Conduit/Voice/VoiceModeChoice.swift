//
//  VoiceModeChoice.swift
//  Conduit
//
//  The profile's voice mode as Settings > Voice > Voice mode lists it. The
//  call screens offer the same list, so a call that won't connect (or one
//  that would be better in another mode) switches without leaving the call.
//

import Foundation

enum VoiceModeChoice: String, CaseIterable, Identifiable {
    case classic, gemini, qwen, gpt, grok, local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .classic: return AppLocalization.string("Classic")
        case .gemini: return AppLocalization.string("Gemini Live")
        case .qwen: return AppLocalization.string("Qwen Live")
        case .gpt: return AppLocalization.string("GPT-Live")
        case .grok: return AppLocalization.string("Grok Live")
        case .local: return AppLocalization.string("Local")
        }
    }

    /// The live engine the mode runs on; nil for Classic.
    var engine: VoiceCallEngine? {
        switch self {
        case .classic: return nil
        case .gemini: return .geminiLive
        case .qwen: return .qwenLive
        case .gpt: return .gptLive
        case .grok: return .grokLive
        case .local: return .localLive
        }
    }

    /// The third-party provider mode that requires one-time voice consent
    /// before connecting, or nil for Classic and Local Live.
    var liveConsentMode: LiveVoiceModeName? {
        switch self {
        case .gemini: return .geminiLive
        case .qwen: return .qwenLive
        case .gpt: return .gptLive
        case .grok: return .grokLive
        case .classic, .local: return nil
        }
    }

    /// The mode a running call is in. Local Live outside agent mode is
    /// Classic's hands-free option, so Settings lists it as Classic.
    init(engine: VoiceCallEngine?, localAgent: Bool = true) {
        switch engine {
        case nil: self = .classic
        case .geminiLive: self = .gemini
        case .qwenLive: self = .qwen
        case .gptLive: self = .gpt
        case .grokLive: self = .grok
        case .localLive: self = localAgent ? .local : .classic
        }
    }
}

extension LiveVoiceModeName {
    /// The voice call engine that runs this live mode.
    var voiceCallEngine: VoiceCallEngine {
        switch self {
        case .geminiLive: return .geminiLive
        case .qwenLive: return .qwenLive
        case .gptLive: return .gptLive
        case .grokLive: return .grokLive
        case .localLive: return .localLive
        }
    }
}

extension VoiceCallEngine {
    /// The live voice mode identity corresponding to this engine.
    var liveVoiceModeName: LiveVoiceModeName {
        switch self {
        case .geminiLive: return .geminiLive
        case .qwenLive: return .qwenLive
        case .gptLive: return .gptLive
        case .grokLive: return .grokLive
        case .localLive: return .localLive
        }
    }
}

/// The call mode the user switched away from when moving to a third-party live
/// provider that may stop on provider consent: tapping "Not Now" returns the
/// call to this mode instead of hanging up (#5185).
struct VoiceModeConsentFallback: Equatable {
    /// The voice mode to restore when consent is declined.
    let choice: VoiceModeChoice
    /// True when the departing call was Local Live outside agent mode
    /// (Classic's hands-free option), which `VoiceModeChoice` lists as
    /// `.classic` while keeping `localLiveEnabled` on and `localLiveAgent` off.
    var handsFreeLocalLive: Bool = false
    /// The third-party provider whose consent panel may return to `choice`.
    let awaitingMode: LiveVoiceModeName
    /// The profile whose mode was switched, so a stale fallback never writes
    /// to another profile.
    let profile: String
    /// The dashboard the switch happened on.
    let dashboardID: UUID?
    /// Whether the departing live call had its microphone muted, so returning
    /// to it on "Not Now" keeps the microphone muted before capture starts.
    var microphoneMuted: Bool = false
}

/// The call screens' mode menu: the mode the call is in, and what picking
/// another does.
struct VoiceModeSwitch {
    let current: VoiceModeChoice
    /// The call runs on another engine than `current` names (Local Live's
    /// hands-free option, listed as Classic), so picking `current` still
    /// moves it.
    var movesOnCurrent = false
    let select: (VoiceModeChoice) -> Void

    /// Whether picking `choice` moves the call.
    func moves(to choice: VoiceModeChoice) -> Bool {
        choice != current || movesOnCurrent
    }
}
