//
//  CallBotIntent.swift
//  Conduit
//
//  "Hey Siri, call <bot> in Conduit" (issue 3421): a phone call to a bot,
//  through CallKit, so it runs like a call from Hermes does: the call
//  screen, the Dynamic Island, hang up from the lock screen. It runs in
//  the background: nothing opens, the call connects to Hermes and a fresh
//  voice conversation with the bot starts, on the speaker unless
//  headphones or a car are connected. iOS places an outgoing call only
//  for an app on screen, so with Conduit in the background or the iPhone
//  locked the bot rings the iPhone instead, answered from the lock screen
//  with no unlock (issue 4067, `HermesNativeCalls.ringBack`). The
//  call goes in the Phone app's Recents, where a tap calls the bot back
//  (`HermesNativeCalls.callBack`).
//
//  Saved shortcuts bind to this type's name: never rename it.
//

import AppIntents
import Foundation

struct CallBotIntent: AppIntent {
    static let title: LocalizedStringResource = "Call a Bot"
    static let description = IntentDescription("Call a bot like a phone call, even from the lock screen.")

    /// iOS 18–25 declaration; see `StartVoiceConversationIntent`. Must stay
    /// a boolean literal for the App Intents metadata processor.
    @available(iOS, deprecated: 26.0, message: "Use supportedModes on iOS 26+; retained for iOS 18–25.")
    static let openAppWhenRun: Bool = false

    /// In the background, and on screen when iOS refuses the call from
    /// there (issue 4067): `perform` asks to come forward itself.
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background, .foreground(.dynamic)]
    }

    /// The dashboard in use's bots: the call connects to it.
    @Parameter(title: "Profile", requestValueDialog: "Which bot should Conduit call?", optionsProvider: ConduitLocalProfileOptions())
    var profile: ConduitProfileEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Call \(\.$profile)")
    }

    init() {}

    init(profile: ConduitProfileEntity) { self.profile = profile }

    @MainActor
    func perform() async throws -> some IntentResult {
        let appState = AppStateRuntimeRegistry.shared.appState
        appState.releaseLaunchDashboardChoice(for: "a shortcut call")
        if appState.isSignedOutForBackgroundRun { throw ShortcutSendError.signInRequired }
        // Siri's list holds the other combined dashboards' bots too.
        guard let id = try SendToHermesIntent.profileOnScreen(profile.id, appState: appState, reason: "a shortcut call").profile else {
            throw ShortcutSendError.callNotStarted
        }
        // Before iOS 26 an intent has no way to come forward: none is
        // offered, so the call's trace names no attempt.
        var forward: (@MainActor () async -> Bool)?
        if #available(iOS 26.0, *) { forward = { await comeForward() } }
        switch await HermesNativeCalls.shared.startCall(profile: id, comeForward: forward) {
        case .started, .ringing: return .result()
        case .unavailable: throw ShortcutSendError.callsUnavailable
        case .busy: throw ShortcutSendError.callAlreadyOn
        case .failed: throw ShortcutSendError.callNotStarted
        }
    }

    /// Brings Conduit on screen for a call iOS refused from the
    /// background, without asking (the user asked for the call). False
    /// before iOS 26, which has no way to, and where iOS won't.
    @MainActor
    private func comeForward() async -> Bool {
        guard #available(iOS 26.0, *), systemContext.currentMode.canContinueInForeground else { return false }
        do {
            try await continueInForeground(alwaysConfirm: false)
            return true
        } catch {
            return false
        }
    }
}

extension ShortcutSendError {
    /// CallKit isn't offered here (a storefront that doesn't allow it).
    static var callsUnavailable: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("Conduit can't make phone calls here. Say \"Talk to Conduit\" to talk to a bot instead.", table: .phone))
    }

    static var callAlreadyOn: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("There's already a call on. End it, then call again.", table: .phone))
    }

    static var callNotStarted: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("Conduit couldn't start the call. Try again.", table: .phone))
    }
}
