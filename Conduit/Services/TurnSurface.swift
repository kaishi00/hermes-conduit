//
//  TurnSurface.swift
//  Conduit
//
//  Where in Conduit a message was sent from, for Hermes (#888). Hermes
//  knows a turn came from Conduit but not whether the user typed it on an
//  iPad or said it to CarPlay while driving, so it answered both with the
//  same long Markdown. Just before a send, Conduit tells the notifier
//  plugin (its `turn-surface` capability) the surface, how the message was
//  entered and the hash of the exact text it sends; the plugin adds one
//  line to the context of the turn with that text, such as
//  "[Conduit: this message came from CarPlay in the user's car, spoken.]".
//  `prompt.submit` refuses keys Hermes doesn't know, so it can't ride there.
//

import CryptoKit
import UIKit

struct TurnSurface: Equatable {
    /// The plugin's wire values. The plugin's own Watch turns name the
    /// Watch themselves; `watch` here is a Watch call's job this phone
    /// starts. `widget` is a widget's button (the Pulse widget's Do it),
    /// which a plugin before 0.164.12 refuses: that turn just has no line.
    enum Place: String {
        case iphone, ipad, mac, vision, carplay, siri, watch, widget
    }

    enum Input: String {
        case typed, spoken
    }

    var place: Place
    /// Unknown for a Shortcut, which may have been spoken or run on its own,
    /// and for a widget's button.
    var input: Input?
    /// A typed message whose reply Read replies aloud will read (notifier
    /// issue 674): the plugin tells Hermes the answer is heard too, so it
    /// isn't sent as a sound file of its own. A plugin before it ignores it.
    var heard = false

    static let capability = "turn-surface"
    static let path = "/api/plugins/conduit_push/turn-surface"
    /// Forgets the report of a send that failed, so the same words sent
    /// from another client in that chat don't take its line.
    static let discardCapability = "turn-surface-discard"
    static let discardPath = "/api/plugins/conduit_push/turn-surface/discard"
    /// A discard that didn't go is tried again after these pauses: until it
    /// lands, the same words sent from another client could take its line.
    static let discardRetryDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(9)]

    /// Whether a discard that failed with `error` may still go on a later
    /// try: not one the plugin refused (a 4xx other than 408 and 429), and
    /// not one the old dashboard answered after a switch (it was dropped).
    static func discardMayGoLater(_ error: Error) -> Bool {
        switch error as? DashboardTicketBridgeError {
        case .answeredAfterSwitch?, .oversizedResponse?:
            return false
        case .http(let status, _)?:
            return status == 0 || status == 408 || status == 429 || status >= 500
        default:
            return true
        }
    }
    /// The send waits at most this long for the plugin, then goes anyway:
    /// a turn without the line is only what Hermes had before.
    static let wait: Duration = .milliseconds(600)
    /// The request's own limit; a send only ever waits `wait` for it.
    static let timeoutMilliseconds = 3_000

    /// Whether the connected plugin takes reports.
    static func isTaken(by plugin: NotifierPluginStatus) -> Bool {
        plugin.reports(capability)
    }

    /// The device this app runs on.
    @MainActor static var device: Place {
        if ProcessInfo.processInfo.isiOSAppOnMac { return .mac }
        switch UIDevice.current.userInterfaceIdiom {
        case .pad: return .ipad
        case .vision: return .vision
        case .mac: return .mac
        default: return .iphone
        }
    }

    /// A message typed or spoken in the app. A spoken one counts as CarPlay's
    /// while CarPlay presents the conversation.
    @MainActor static func message(spoken: Bool, carPlay: Bool, device: Place? = nil, heard: Bool = false) -> TurnSurface {
        let device = device ?? Self.device
        guard spoken else { return TurnSurface(place: device, input: .typed, heard: heard) }
        return TurnSurface(place: carPlay ? .carplay : device, input: .spoken)
    }

    static let shortcut = TurnSurface(place: .siri, input: nil)
    /// A tap on a widget's button, in words Conduit wrote.
    static let widget = TurnSurface(place: .widget, input: nil)

    /// A voice call's background job: its request was spoken, on the Watch
    /// for a Watch call's job, else where `message` says a spoken one was.
    @MainActor static func voiceJob(fromWatch: Bool, carPlay: Bool, device: Place? = nil) -> TurnSurface {
        fromWatch ? TurnSurface(place: .watch, input: .spoken) : message(spoken: true, carPlay: carPlay, device: device)
    }

    /// `text` is exactly what `prompt.submit` sends: the plugin matches the
    /// turn by it, so a message that steers a running turn labels no other.
    func body(runtimeSessionID: String, text: String) -> [String: Any] {
        let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        return withoutWords.merging(["session_id": runtimeSessionID, "text_sha256": digest]) { mine, _ in mine }
    }

    /// The report without the message it's for: a voice message Hermes
    /// writes out itself takes it along (VoiceMessageArrival).
    var withoutWords: [String: Any] {
        var body: [String: Any] = ["surface": place.rawValue]
        if let input { body["input"] = input.rawValue }
        if heard, input != .spoken { body["heard"] = true }
        return body
    }

    /// The discard route's body for the report `body(runtimeSessionID:text:)` made.
    static func discardBody(runtimeSessionID: String, text: String) -> [String: Any] {
        let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        return ["session_id": runtimeSessionID, "text_sha256": digest]
    }
}
