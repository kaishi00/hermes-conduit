//
//  ChatVoiceButtonAction.swift
//  Conduit
//
//  What the mic in a chat's composer does: dictate into the draft, or
//  record a voice message. One app-wide choice (Settings > Appearance),
//  which a profile can override (Settings > Voice), and it holds whether
//  the keyboard is up or down. The composer has that one mic and no other.
//  A live call is always the round button beside the resting composer on
//  an iPhone or iPad, and the waveform at the composer's bottom right
//  while it's open for typing; on a Mac it is the chat's top bar's call
//  button (issue 1534). Before issue 4082 the round button followed this
//  choice and the composer kept a second mic that always dictated.
//

import Foundation

enum ChatVoiceButtonAction: String, CaseIterable, Equatable {
    case dictation
    case voiceMessage = "voice_message"

    /// The app-wide choice, in UserDefaults (synced as
    /// `app.chat_voice_button`).
    static let key = "conduit.v2.chatVoiceButton"
    /// What the composer's mic always did before it had a choice. A
    /// stored `live_call`, from before issue 4082, reads as this too:
    /// the call has its own button now, and that mic dictated.
    static let defaultValue = ChatVoiceButtonAction.dictation

    /// The choices Settings offers.
    static var offered: [ChatVoiceButtonAction] {
        allCases.filter(\.isAvailable)
    }

    /// Whether this build can do it. Every choice can today; one added
    /// later reads as unknown to an older build instead.
    var isAvailable: Bool { true }

    /// The profile's override when it has one, else the app's choice. An
    /// unknown or unavailable value (written by a newer Conduit, or an
    /// older one's `live_call`) reads as the next one down, then the
    /// default.
    static func resolved(profile: String?, app: String?) -> ChatVoiceButtonAction {
        if let profile, let action = ChatVoiceButtonAction(rawValue: profile), action.isAvailable {
            return action
        }
        if let app, let action = ChatVoiceButtonAction(rawValue: app), action.isAvailable {
            return action
        }
        return defaultValue
    }

    /// A stored profile choice as Settings offers it: nil for none, or
    /// for one this build can't do.
    static func offeredChoice(_ raw: String?) -> ChatVoiceButtonAction? {
        guard let raw, let action = ChatVoiceButtonAction(rawValue: raw), action.isAvailable else { return nil }
        return action
    }

    var title: String {
        switch self {
        case .voiceMessage: return AppLocalization.string("Voice message")
        case .dictation: return AppLocalization.string("Dictation", table: .voice)
        }
    }

    /// The mic's glyph: a voice message's is a person speaking, so it
    /// never reads as the keyboard's dictation mic beside it (issue 3807).
    var symbol: String {
        switch self {
        case .voiceMessage: return "person.wave.2"
        case .dictation: return "mic"
        }
    }

    /// On a Mac a live call starts from the chat's header, as a desktop
    /// client's call button does, rather than from a round button over the
    /// corner of the transcript (issue 1534).
    static func liveCallInHeader(onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) -> Bool {
        onMac
    }

    /// Whether the round call button stands beside the chat's composer:
    /// on an iPhone or iPad, where it is the chat's call.
    static func roundButtonBeside(onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) -> Bool {
        !liveCallInHeader(onMac: onMac)
    }

    /// Whether the chat's header has the call button: on a Mac, where the
    /// round button doesn't stand.
    static func headerCallButton(onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) -> Bool {
        liveCallInHeader(onMac: onMac)
    }
}

/// A request for the open chat's composer to start dictating.
struct ComposerDictationRequest: Equatable {
    let id = UUID()
    let sessionID: String?
}

extension AppState {
    func requestComposerDictation() {
        composerDictationRequest = ComposerDictationRequest(sessionID: activeSessionId)
    }

    /// The composer took the request: it started, or it belongs to another
    /// chat and dropped it.
    func consumeComposerDictationRequest(_ id: UUID) {
        guard composerDictationRequest?.id == id else { return }
        composerDictationRequest = nil
    }
}
