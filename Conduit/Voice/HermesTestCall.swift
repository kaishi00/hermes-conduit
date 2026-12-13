//
//  HermesTestCall.swift
//  Conduit
//
//  Settings' Try a test call (plugin 0.239+, capability `call-test`): the
//  host rings the device calls go to at once, through the relay the way
//  Hermes' own calls go, with no chat and no model, and answers where it
//  went or where it stopped. Answered, the call says calls work and hangs
//  up. Before, the button only opened a chat with "Call me now to test
//  calls." for the user to send, and every step after it (the model's tool
//  call, the turn's end, the pairing, Apple) failed without a word (Eric,
//  2026-12-06).
//

import AVFoundation
import Foundation

/// Where the host's test ring went, as POST /calls/test answers.
struct HermesTestCallResult: Equatable {
    enum Outcome: String, Equatable {
        /// Apple took the ring for the device calls go to.
        case rang
        /// The relay sent a notification instead (`ringRefused` says why).
        case notRung = "not_rung"
        /// The device turned off this kind of notification.
        case muted
        /// Neither the ring nor the notification reached Apple (`reason`;
        /// `ringRefused` too when the ring itself was refused).
        case appleRefused = "apple_refused"
        /// The relay knows none of the profile's devices.
        case refused
        /// Something in front of the relay refused the host.
        case blocked
        /// The relay couldn't be reached or failed.
        case relayFailed = "relay_failed"
        /// No iPhone is paired; a computer asking for rings rang.
        case computer
        /// No iPhone is paired and no computer is asking for rings.
        case nowhere
    }

    let outcome: Outcome
    /// The device calls ring, as it named itself when it paired.
    var deviceName: String?
    /// The first 8 characters of its relay installation id.
    var deviceInstallation: String?
    /// Why it didn't ring (with `notRung` or `appleRefused`): `no_ring_token`,
    /// `no_call`, `apns_unreachable`, or Apple's reason.
    var ringRefused: String?
    /// Apple's reason for refusing it outright.
    var reason: String?

    /// The plugin's own words for a call that couldn't go: a word the relay
    /// sent, never free text.
    private static func word(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.range(of: #"^[A-Za-z0-9_.' -]{1,80}$"#, options: .regularExpression) != nil else { return nil }
        return text
    }

    static func parse(_ response: [String: Any]) -> HermesTestCallResult? {
        guard response["ok"] as? Bool == true, let test = response["test"] as? [String: Any],
              let outcome = (test["outcome"] as? String).flatMap(Outcome.init(rawValue:)) else { return nil }
        let device = test["device"] as? [String: Any] ?? [:]
        let name = ((device["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        return HermesTestCallResult(
            outcome: outcome,
            deviceName: name,
            deviceInstallation: word(device["installation"]),
            ringRefused: word(test["ring_refused"]),
            reason: word(test["reason"])
        )
    }

    /// It rang somewhere.
    var rang: Bool { outcome == .rang || outcome == .computer }

    /// The device it went to is this one: its installation id starts with
    /// the one the host named.
    func wentHere(thisInstallationID: String?) -> Bool {
        guard let short = deviceInstallation, short.count == 8, let here = thisInstallationID else { return false }
        return here.lowercased().hasPrefix(short.lowercased())
    }

    /// What Settings says, in the app's language. `developmentBuild`: this
    /// copy of Conduit is development-signed, so Apple refuses its tokens
    /// through the relay.
    func message(thisInstallationID: String?, developmentBuild: Bool) -> String {
        let here = wentHere(thisInstallationID: thisInstallationID)
        let name = deviceName ?? AppLocalization.string("The paired device", table: .voice)
        let devHint = AppLocalization.string("A development build of Conduit can't be rung through the relay. Install Conduit from TestFlight or the App Store.", table: .voice)
        switch outcome {
        case .rang:
            return here
                ? AppLocalization.string("Rang this iPhone. Answer it to hear that calls work.", table: .voice)
                : AppLocalization.string("Rang \(name). Calls from this profile go to that device.", table: .voice)
        case .computer:
            return AppLocalization.string("Rang Conduit on your computer. No iPhone is paired with this profile.", table: .voice)
        case .notRung:
            let lead = AppLocalization.string("\(name) got a notification instead of a ring.", table: .voice)
            switch ringRefused {
            case "no_ring_token"?:
                return lead + " " + AppLocalization.string("It gave the relay no call token. Turn on Ring like a phone call in Settings > Calls from Hermes on that device.", table: .voice)
            case "BadDeviceToken"?:
                return lead + " " + devHint
            case let reason?:
                return lead + " " + AppLocalization.string("Apple refused its call token (\(reason)).", table: .voice)
            case nil:
                // An older relay doesn't say; on this device a development
                // build is the likely cause.
                return here && developmentBuild ? lead + " " + devHint : lead
            }
        case .muted:
            return AppLocalization.string("Nothing rang: \(name) turned off this kind of notification.", table: .voice)
        case .appleRefused:
            let line = AppLocalization.string("Nothing reached \(name): Apple refused it (\(reason ?? "?")).", table: .voice)
            return reason == "BadDeviceToken" || ringRefused == "BadDeviceToken" ? line + " " + devHint : line
        case .refused:
            return AppLocalization.string("Nothing rang: the relay no longer knows this profile's devices. Pair this profile again in Settings > Notifications.", table: .voice)
        case .blocked:
            return AppLocalization.string("Nothing rang: something in front of the push relay, such as a firewall or blocklist, refused your Hermes host.", table: .voice)
        case .relayFailed:
            return AppLocalization.string("Nothing rang: the push relay couldn't take the call. Try again in a moment.", table: .voice)
        case .nowhere:
            return AppLocalization.string("Nothing rang: no device is paired with this profile, and no computer running Conduit is asking for its calls.", table: .voice)
        }
    }
}

/// Why Settings' Try a test call has no answer to show.
enum HermesTestCallFailure: Error, Equatable {
    /// The request didn't reach the host, or the host failed it.
    case unreachable
    /// The host answered in a way this build can't read.
    case notUnderstood
    /// The dashboard turned the request down for a sign-in that ran out.
    case signInNeeded

    /// A failed test-call request, told apart: an answer this build can't
    /// read (a newer plugin's outcome, or a body that isn't JSON, which
    /// JSONSerialization throws as Cocoa error 3840) went out; only a
    /// failed request is the connection's fault, unless the dashboard
    /// asked for a fresh sign-in.
    init(_ error: Error) {
        if case DashboardTicketBridgeError.signInRequired = error {
            self = .signInNeeded
            return
        }
        let ns = error as NSError
        let unreadable = error as? HermesCallsError == .malformed || error is DecodingError
            || (ns.domain == NSCocoaErrorDomain && ns.code == 3840)
        self = unreadable ? .notUnderstood : .unreachable
    }

    var message: String {
        switch self {
        case .unreachable:
            return AppLocalization.string("Couldn't reach Hermes to ring. Check your connection and try again.", table: .voice)
        case .notUnderstood:
            return AppLocalization.string("Hermes answered in a way this version of Conduit doesn't understand. Update Conduit and try again.", table: .voice)
        case .signInNeeded:
            return AppLocalization.string("Your sign-in to this dashboard ran out, so nothing rang. Sign in again and try once more.", table: .voice)
        }
    }
}

enum HermesTestCall {
    /// The chat a test ring names (the plugin's calls.TEST_CALL_SESSION).
    /// No chat has it: a call naming it is a test.
    static let sessionID = "conduit-test-call"

    static func isTest(_ target: ConduitNotificationTarget?) -> Bool {
        guard let target else { return false }
        return target.sessionId == sessionID || target.call?.sessionIDs == [sessionID]
    }

    /// This copy of Conduit is development-signed (an Xcode build): its push
    /// tokens are Apple's sandbox ones, which the relay, sending through
    /// Apple's production service, can't ring. TestFlight and App Store
    /// builds carry no provisioning profile.
    static let isDevelopmentBuild: Bool = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1) else { return false }
        return developmentProfile(text)
    }()

    static func developmentProfile(_ text: String) -> Bool {
        text.range(of: #"<key>aps-environment</key>\s*<string>development</string>"#, options: .regularExpression) != nil
    }

    /// What an answered test call says, in the app's language.
    static func spokenLine(callerName: String) -> String {
        AppLocalization.string("This is a test call from \(callerName). Calls from Hermes ring this iPhone. Goodbye.", table: .voice)
    }
}

/// Says a line on the call's audio, then returns: once it's said, after a
/// time sized to the line (15 s at least), or when the task is cancelled. The test call's line, and a
/// GPT-Live call from Hermes' own line when the model never opens it
/// (issue 4445).
@MainActor
final class CallLineSpeaker {
    static let shared = CallLineSpeaker()

    private let synthesizer = AVSpeechSynthesizer()

    func say(_ text: String) async {
        // Cancelled before it starts (the speaker muted, someone spoke): nothing is said.
        guard !Task.isCancelled else { return }
        let utterance = AVSpeechUtterance(string: text)
        // The app's language (the line is written in it), else the system's.
        let language = AppLanguage.current.localizationIdentifier ?? Locale.preferredLanguages.first
        utterance.voice = language.flatMap { AVSpeechSynthesisVoice(language: $0) }
        synthesizer.speak(utterance)
        // About 12 characters a second at the default rate, with room: a
        // question read with its choices isn't cut off mid-choice.
        let deadline = Date().addingTimeInterval(max(15, Double(text.count) / 8))
        try? await Task.sleep(for: .milliseconds(300))
        while synthesizer.isSpeaking, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(150))
        }
        synthesizer.stopSpeaking(at: .immediate)
        // The last word leaves the speaker before the call's audio stops.
        if !Task.isCancelled { try? await Task.sleep(for: .milliseconds(400)) }
    }
}
