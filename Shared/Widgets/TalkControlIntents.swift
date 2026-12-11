//
//  TalkControlIntents.swift
//  Conduit and its widgets
//
//  The Talk and Voice Message controls' actions (issue 3826): Control
//  Center, the Lock Screen and the Action Button start a voice
//  conversation, as Talk to Conduit does, or open Conduit on a new chat
//  with a voice message already recording, as Start Voice Message does.
//  Built into the app and the widget extension, as the New Chat control's
//  is (NewChatControlIntent.swift): an `OpenIntent`, so `perform()` runs in
//  the app, which sets the handlers at launch; the extension has none and
//  only opens the app, holding no credentials.
//
//  The controls bind to these types' names: never rename them.
//

import AppIntents
import Foundation

struct OpenTalkIntent: OpenIntent {
    static let title: LocalizedStringResource = "Talk"
    static let description = IntentDescription("Open Conduit and start a voice conversation.")
    /// Talk to Conduit is the one Shortcuts and Siri list.
    static let isDiscoverable: Bool = false

    @Parameter(title: "Talk")
    var target: TalkControlTarget

    init() { target = .talk }

    @MainActor
    func perform() async throws -> some IntentResult {
        TalkControlRequests.talk?()
        return .result()
    }
}

struct OpenVoiceMessageIntent: OpenIntent {
    static let title: LocalizedStringResource = "Voice Message"
    static let description = IntentDescription("Open Conduit on a new chat, recording a voice message.")
    /// Start Voice Message is the one Shortcuts and Siri list.
    static let isDiscoverable: Bool = false

    @Parameter(title: "Voice Message")
    var target: VoiceMessageControlTarget

    init() { target = .voiceMessage }

    @MainActor
    func perform() async throws -> some IntentResult {
        TalkControlRequests.voiceMessage?()
        return .result()
    }
}

/// What the Talk control opens. Each OpenIntent needs a target type of
/// its own (the App Intents export refuses two sharing one).
enum TalkControlTarget: String, AppEnum {
    case talk

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Talk"
    static let caseDisplayRepresentations: [TalkControlTarget: DisplayRepresentation] = [
        .talk: "Talk",
    ]
}

/// What the Voice Message control opens.
enum VoiceMessageControlTarget: String, AppEnum {
    case voiceMessage

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Voice Message"
    static let caseDisplayRepresentations: [VoiceMessageControlTarget: DisplayRepresentation] = [
        .voiceMessage: "Voice Message",
    ]
}

/// Where the controls' starts go: the app sets them at launch.
enum TalkControlRequests {
    @MainActor static var talk: (@MainActor () -> Void)?
    @MainActor static var voiceMessage: (@MainActor () -> Void)?
}
