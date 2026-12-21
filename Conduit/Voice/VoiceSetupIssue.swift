//
//  VoiceSetupIssue.swift
//  Conduit
//
//  Why Voice can't start, named by what the user has to fix and where.
//  A bare "Voice unavailable" on CarPlay read as "CarPlay doesn't work" to
//  an App Store reviewer whose Voice was simply never turned on, so every
//  surface says which thing is missing and where it is fixed.
//

import AVFoundation

/// The voice modes that run on the Hermes host, named as Voice settings
/// names them.
enum LiveVoiceModeName: Equatable {
    case geminiLive
    case qwenLive
    case gptLive
    case grokLive
    /// Interpreter (Gradium S2S translation), not an agent: the host's
    /// Gradium key hears the caller and speaks the translation back.
    case gradiumLive
    /// Local Live in agent mode: the host's fast model calls the tools.
    case localLive

    var displayName: String {
        switch self {
        case .geminiLive: return "Gemini Live"
        case .qwenLive: return AppLocalization.string("Qwen Live")
        case .gptLive: return "GPT-Live"
        case .grokLive: return "Grok Live"
        case .gradiumLive: return AppLocalization.string("Interpreter")
        case .localLive: return AppLocalization.string("Local Live")
        }
    }

    /// Stored in consent settings (health reads by voice).
    var storageID: String {
        switch self {
        case .geminiLive: return "gemini-live"
        case .qwenLive: return "qwen-live"
        case .gptLive: return "gpt-live"
        case .grokLive: return "grok-live"
        case .gradiumLive: return "gradium-live"
        case .localLive: return "local-live"
        }
    }

    /// The company that runs the model, which receives what it reads.
    var company: String {
        switch self {
        case .geminiLive: return "Google"
        case .qwenLive: return "Alibaba Cloud"
        case .gptLive: return "OpenAI"
        case .grokLive: return "xAI"
        case .gradiumLive: return "Gradium"
        // Whichever model the user set their Hermes host to run for it.
        case .localLive: return AppLocalization.string("your Hermes host's model", table: .voice)
        }
    }

    static let all: [LiveVoiceModeName] = [.geminiLive, .qwenLive, .gptLive, .grokLive, .gradiumLive, .localLive]
}

/// What a live voice mode's host check found wrong, kept by the live
/// controllers so CarPlay can say it without the phone's full message.
enum LiveVoiceHostIssue: Equatable {
    /// The Hermes notifier plugin (or its routes for this mode) is missing.
    case pluginMissing
    /// The Hermes notifier plugin is installed on the host but turned off for
    /// this profile; `remedy` tells the user how to enable it.
    case pluginOff(String)
    /// The host has the plugin but can't run the mode (no key, no sign-in).
    case notSetUp

    init?(_ availability: GeminiLiveAvailability) {
        switch availability {
        case .available: return nil
        case .pluginMissing: self = .pluginMissing
        case .unavailable(let reason):
            if let reason, DashboardTicketBridgeError.isPluginOffDetail(reason) {
                self = .pluginOff(reason)
            } else {
                self = .notSetUp
            }
        }
    }

    init?(_ availability: GPTLiveAvailability) {
        switch availability {
        case .available: return nil
        case .pluginMissing: self = .pluginMissing
        case .unavailable(let reason):
            if let reason, DashboardTicketBridgeError.isPluginOffDetail(reason) {
                self = .pluginOff(reason)
            } else {
                self = .notSetUp
            }
        }
    }

    init?(_ availability: GrokLiveAvailability) {
        switch availability {
        case .available: return nil
        case .pluginMissing: self = .pluginMissing
        case .unavailable(let reason):
            if let reason, DashboardTicketBridgeError.isPluginOffDetail(reason) {
                self = .pluginOff(reason)
            } else {
                self = .notSetUp
            }
        }
    }

    init?(_ availability: GradiumLiveAvailability) {
        switch availability {
        case .available: return nil
        case .pluginMissing: self = .pluginMissing
        case .unavailable(let reason):
            if let reason, DashboardTicketBridgeError.isPluginOffDetail(reason) {
                self = .pluginOff(reason)
            } else {
                self = .notSetUp
            }
        }
    }

    /// The host issue behind an availability check that threw, if it was one.
    init?(error: any Error) {
        switch error {
        case GeminiLiveTokenError.unavailable(let availability): self.init(availability)
        case GeminiLiveTokenError.providerUnavailable(let availability, _): self.init(availability)
        case GPTLiveClientError.unavailable(let availability): self.init(availability)
        case GrokLiveClientError.unavailable(let availability): self.init(availability)
        case GradiumLiveClientError.unavailable(let availability): self.init(availability)
        case LocalLiveClientError.pluginOff(let remedy):
            self = .pluginOff(remedy)
        case LocalLiveClientError.unavailable(let reason):
            if reason == LocalLiveProtocol.pluginMissingReason {
                self = .pluginMissing
            } else if DashboardTicketBridgeError.isPluginOffDetail(reason) {
                self = .pluginOff(reason)
            } else {
                self = .notSetUp
            }
        default: return nil
        }
    }
}

enum VoiceSetupIssue: Equatable {
    /// No Hermes dashboard is signed in on this iPhone.
    case notSignedIn
    /// Conduit isn't connected to Hermes.
    case notConnected
    /// Classic Voice was never turned on for this profile on this device.
    case voiceOff
    /// iOS microphone access is denied for Conduit.
    case microphoneDenied
    /// iOS Speech Recognition is denied, and on-device transcription is chosen.
    case speechRecognitionDenied
    /// On-device transcription is chosen but doesn't support the language.
    case speechRecognitionUnsupported(locale: String)
    /// Hermes has no ready speech-to-text provider. `detail` is the gateway's
    /// own explanation when it gave one.
    case noSpeechToText(detail: String?)
    /// Hermes has no ready text-to-speech provider.
    case noTextToSpeech
    /// The Hermes host can't run this live voice mode.
    case liveModeNotSetUp(LiveVoiceModeName)
    /// The Hermes notifier plugin this live voice mode needs is missing.
    case notifierPluginMissing
    /// The Hermes notifier plugin is installed on the host but turned off for
    /// this profile; `detail` carries the host's enable remedy when known.
    case notifierPluginOff(detail: String?)
    /// The user hasn't yet allowed this live voice mode's provider to hear
    /// them (#827). Only the phone asks.
    case providerConsentNeeded(LiveVoiceModeName)

    /// The phone's full message: what is wrong and where to fix it.
    var message: String {
        switch self {
        case .notSignedIn:
            return AppLocalization.string("Sign in to Hermes on your iPhone before starting voice.", table: .voice)
        case .notConnected:
            return AppLocalization.string("Connect to Hermes before starting voice.", table: .voice)
        case .voiceOff:
            return AppLocalization.string("Voice is off for this profile. Turn on \"Enable voice on this device\" in Settings > Voice.", table: .voice)
        case .microphoneDenied:
            return VoiceAudioError.microphonePermissionDenied.localizedDescription
        case .speechRecognitionDenied:
            return SystemSettings.worded(
                iPhone: AppLocalization.string("Allow Speech Recognition for Conduit in iPhone Settings > Conduit, or choose another speech-to-text option in Settings > Voice.", table: .voice),
                iPad: AppLocalization.string("Allow Speech Recognition for Conduit in iPad Settings > Conduit, or choose another speech-to-text option in Settings > Voice.", table: .voice),
                mac: AppLocalization.string("Allow Speech Recognition for Conduit in System Settings → Privacy & Security → Speech Recognition, or choose another speech-to-text option in Settings > Voice.", table: .voice)
            )
        case .speechRecognitionUnsupported(let locale):
            return AppLocalization.string("On-device Apple speech recognition doesn't support \(locale). Choose another speech-to-text option in Settings > Voice.", table: .voice)
        case .noSpeechToText(let detail):
            if let detail, !detail.isEmpty { return detail }
            return AppLocalization.string("This Hermes profile has no ready speech-to-text provider. Set one up in Settings > Voice.", table: .voice)
        case .noTextToSpeech:
            return AppLocalization.string("This Hermes profile has no ready text-to-speech provider. Set one up in Settings > Voice.", table: .voice)
        case .liveModeNotSetUp(let mode):
            return AppLocalization.string("\(mode.displayName) isn't set up on your Hermes server. Settings > Voice shows what it needs.", table: .voice)
        case .notifierPluginMissing:
            return PluginUpdateAsk.text(AppLocalization.string("Install or update the Hermes notifier plugin on your Hermes server."))
        case .notifierPluginOff(let detail):
            if let detail, !detail.isEmpty { return detail }
            return AppLocalization.string("Turn on the Conduit plugin on your Hermes host.", table: .voice)
        case .providerConsentNeeded(let mode):
            return AppLocalization.string("\(mode.displayName) sends your voice to \(mode.company). Allow it in Conduit on your iPhone to start the call.", table: .voice)
        }
    }

    /// Short titles for the CarPlay screen, longest first; CarPlay shows the
    /// longest one that fits. Each names the fix, never failure internals.
    /// Translations keep the same order: longest first.
    var carPlayTitleVariants: [String] {
        switch self {
        case .notSignedIn:
            return [
                AppLocalization.string("Sign in to Conduit on your iPhone", table: .voice),
                AppLocalization.string("Sign in on iPhone", table: .voice),
            ]
        case .notConnected:
            return [
                AppLocalization.string("Can't reach Hermes. Check your iPhone.", table: .voice),
                AppLocalization.string("Can't reach Hermes"),
            ]
        case .voiceOff:
            return [
                AppLocalization.string("Voice is off: Conduit Settings > Voice", table: .voice),
                AppLocalization.string("Turn on Voice in Conduit", table: .voice),
                AppLocalization.string("Voice is off", table: .voice),
            ]
        case .microphoneDenied:
            return [
                AppLocalization.string("Allow the mic in iPhone Settings", table: .voice),
                AppLocalization.string("Microphone not allowed", table: .voice),
            ]
        case .speechRecognitionDenied:
            return [
                AppLocalization.string("Allow Speech Recognition for Conduit", table: .voice),
                AppLocalization.string("Speech Recognition is off", table: .voice),
            ]
        case .speechRecognitionUnsupported:
            return [
                AppLocalization.string("Change speech to text in Conduit", table: .voice),
                AppLocalization.string("Speech to text unavailable", table: .voice),
            ]
        case .noSpeechToText:
            return [
                AppLocalization.string("Set up speech to text in Conduit", table: .voice),
                AppLocalization.string("No speech to text", table: .voice),
            ]
        case .noTextToSpeech:
            return [
                AppLocalization.string("Set up assistant voice in Conduit", table: .voice),
                AppLocalization.string("No assistant voice", table: .voice),
            ]
        case .liveModeNotSetUp(let mode):
            return [
                AppLocalization.string("\(mode.displayName) isn't set up on Hermes", table: .voice),
                AppLocalization.string("\(mode.displayName) not set up", table: .voice),
            ]
        case .notifierPluginMissing:
            return [
                PluginUpdateAsk.title(AppLocalization.string("Update the Hermes notifier plugin", table: .voice)),
                PluginUpdateAsk.title(AppLocalization.string("Plugin update needed", table: .voice)),
            ]
        case .notifierPluginOff:
            return [
                AppLocalization.string("Enable Conduit plugin on Hermes", table: .voice),
                AppLocalization.string("Conduit plugin is off", table: .voice),
            ]
        case .providerConsentNeeded(let mode):
            return [
                AppLocalization.string("Allow \(mode.displayName) on your iPhone", table: .voice),
                AppLocalization.string("Allow on your iPhone", table: .voice),
            ]
        }
    }

    /// Whether iOS has denied Conduit the microphone (not merely unasked).
    static var isMicrophoneDenied: Bool {
        AVAudioApplication.shared.recordPermission == .denied
    }
}
