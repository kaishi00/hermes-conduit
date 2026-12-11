//
//  StartVoiceMessageIntent.swift
//  Conduit
//
//  Start Voice Message for Siri, Shortcuts and the Action Button (issue
//  3826): opens Conduit on a fresh chat with a voice message already
//  recording, in the profile picked (the one on screen when none is). It
//  is New Chat's launch (NewChatIntent.swift), whose chat records instead
//  of bringing the keyboard up; the recording goes when the person sends
//  it, as one the composer's mic started.
//
//  Saved shortcuts and the Action Button bind to this type's name: never
//  rename it.
//

import AppIntents
import Foundation

struct StartVoiceMessageIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Voice Message"
    static let description = IntentDescription("Open Conduit on a new chat, recording a voice message.")

    /// iOS 18–25 declaration; see `StartVoiceConversationIntent`. Must stay
    /// a boolean literal for the App Intents metadata processor. The
    /// microphone records only in the foreground app.
    @available(iOS, deprecated: 26.0, message: "Use supportedModes on iOS 26+; retained for iOS 18–25.")
    static let openAppWhenRun: Bool = true

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        .foreground(.immediate)
    }

    /// The profile to start it in; the one on screen when left empty.
    @Parameter(title: "Profile") var profile: ConduitProfileEntity?

    init() {}

    init(profile: ConduitProfileEntity?) { self.profile = profile }

    @MainActor
    func perform() async throws -> some IntentResult {
        // With no dashboard signed in, Conduit opens on its sign-in.
        AppStateRuntimeRegistry.shared.appState.startVoiceMessageFromShortcut(profile: profile?.id)
        return .result()
    }
}
