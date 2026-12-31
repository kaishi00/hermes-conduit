//
//  TalkToHermesIntent.swift
//  Conduit Watch
//
//  One press to a call: the Action button on Apple Watch Ultra, Control
//  Center and the Smart Stack (as a control, watchOS 26), Siri and the
//  Shortcuts app run these intents; the Talk to Hermes complication opens
//  WatchCallURL.talk. Built into the Watch app and its widget extension,
//  as a control that opens its app needs (WidgetKit, "Creating controls
//  to perform actions across the system"); the call starts in the app.
//

import AppIntents
import Foundation

struct TalkToHermesIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk to Hermes"
    static let description = IntentDescription("Starts a voice call to Hermes on your Watch.")

    /// watchOS before 26 (the Watch app's floor). A boolean literal: the
    /// App Intents metadata processor reads it.
    @available(watchOS, deprecated: 26.0, message: "Use supportedModes on watchOS 26+; retained for watchOS 10–25.")
    static let openAppWhenRun: Bool = true

    /// The call needs the app in front: the microphone and the call screen
    /// belong to it.
    @available(watchOS 26.0, *)
    static var supportedModes: IntentModes {
        .foreground(.immediate)
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchCallRequests.handler?("intent")
        return .result()
    }
}

/// The control's action: an `OpenIntent`, which Apple documents as the way
/// a control opens its app, so `perform()` runs in the app with its
/// handler set rather than in the widget extension.
struct OpenTalkToHermesIntent: OpenIntent {
    static let title: LocalizedStringResource = "Talk to Hermes"
    static let description = IntentDescription("Starts a voice call to Hermes on your Watch.")
    static let isDiscoverable: Bool = false

    @Parameter(title: "Talk to Hermes")
    var target: WatchCallTarget

    init() { target = .call }

    @MainActor
    func perform() async throws -> some IntentResult {
        WatchCallRequests.handler?("control")
        return .result()
    }
}

/// What the control opens: only a call.
enum WatchCallTarget: String, AppEnum {
    case call

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Talk to Hermes"
    static let caseDisplayRepresentations: [WatchCallTarget: DisplayRepresentation] = [
        .call: "Talk to Hermes",
    ]
}

/// Where a call asked for from outside the app goes: the Watch app sets
/// it at launch; the widget extension has none and only opens the app.
enum WatchCallRequests {
    @MainActor static var handler: (@MainActor (String) -> Void)?
}

/// The URLs the watch face complications open the app with: into a call, or
/// to the home screen with none.
enum WatchCallURL {
    static let talk = URL(string: "conduitwatch://talk")!
    static let home = URL(string: "conduitwatch://home")!

    static func isTalk(_ url: URL) -> Bool { matches(url, talk) }
    static func isHome(_ url: URL) -> Bool { matches(url, home) }

    private static func matches(_ url: URL, _ known: URL) -> Bool {
        url.scheme == known.scheme && url.host == known.host
    }
}
