//
//  VoiceTypes.swift
//  Conduit
//
//  The audio layer is deliberately independent of SwiftUI so it can be
//  exercised with deterministic capture, playback, and gateway test doubles.
//

import Foundation

enum VoiceConversationState: Equatable {
    case idle
    case listening
    case transcribing
    case thinking
    case speaking
    case muted
    case failed(String)
}

struct VoiceCapabilitySnapshot: Equatable {
    var isGatewayConnected: Bool
    var supportsTranscription: Bool
    var supportsSpeech: Bool
    var unavailableReason: String?
    /// Hermes' text-to-speech provider for the profile ("edge", "openai"…),
    /// empty when unknown.
    var selectedTTSProvider: String = ""

    /// Computed so the reason re-resolves under the in-app App Language.
    static var unavailable: VoiceCapabilitySnapshot {
        VoiceCapabilitySnapshot(
            isGatewayConnected: false,
            supportsTranscription: false,
            supportsSpeech: false,
            unavailableReason: AppLocalization.string("Your Hermes server doesn't offer voice. Update Hermes to use Voice.", table: .voice)
        )
    }
}

struct VoiceProviderDescriptor: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case stt, tts }

    var id: String
    var displayName: String
    var kind: Kind
    var models: [String]
    var voices: [String]
    var supportsStreaming: Bool

    init(id: String, displayName: String, kind: Kind, models: [String] = [], voices: [String] = [], supportsStreaming: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.models = models
        self.voices = voices
        self.supportsStreaming = supportsStreaming
    }
}

/// The built-in spoken Stop and End Conversation phrases, in the app
/// language. Each language's list is a catalog value ("stop|stop
/// talking|be quiet"), so a new language brings its own phrases the same
/// way it brings its strings.
enum VoiceSpokenCommandDefaults {
    static let englishStopPhrases = VoiceSpokenCommands.previousDefaultStopPhrases
    static let englishEndConversationPhrases = VoiceSpokenCommands.previousDefaultEndConversationPhrases

    static var stopPhrases: [String] {
        phrases(
            catalogValue: AppLocalization.string("Built-in stop phrases"),
            key: "Built-in stop phrases",
            fallback: englishStopPhrases
        )
    }

    static var endConversationPhrases: [String] {
        phrases(
            catalogValue: AppLocalization.string("Built-in end conversation phrases"),
            key: "Built-in end conversation phrases",
            fallback: englishEndConversationPhrases
        )
    }

    /// Splits a catalog value on "|". A missing entry resolves to its key
    /// (AppLocalization's fallback contract), which means English.
    static func phrases(catalogValue: String, key: String, fallback: [String]) -> [String] {
        guard catalogValue != key else { return fallback }
        let phrases = VoiceSpokenCommands.canonicalizedPhraseList(catalogValue.components(separatedBy: "|"))
        return phrases.isEmpty ? fallback : phrases
    }
}

struct VoiceProfilePreferences: Codable, Equatable {
    var outputMuted: Bool = false
    /// Whether a completed assistant response automatically opens the next
    /// listening turn. Does not control session lifetime, user pause,
    /// barge-in, or route policy.
    var continuousConversation: Bool = true
    var continueWakeConversation: Bool = false
    /// Whether an open classic Voice conversation keeps listening with the
    /// phone locked or Conduit in the background, like a live call. Nil is
    /// off.
    var keepListeningWhenLocked: Bool? = nil
    /// Push to talk in Classic voice (#886): hold the main button to speak,
    /// release to send. Silence never ends a held turn. Nil is off.
    var pushToTalk: Bool? = nil
    /// How long a pause ends a hands-free turn in Classic voice (issue
    /// 5268). Nil is Standard.
    var turnPause: VoiceTurnPause? = nil
    /// What the mic in a chat's composer does on this profile
    /// (`ChatVoiceButtonAction` raw value). Nil follows the app's choice.
    var chatVoiceButton: String? = nil
    /// Spoken phrases that stop the current reply. Nil follows the app
    /// language's built-ins (`resolvedSpokenStopPhrases`); a list is the
    /// user's own. An empty list disables the category.
    var spokenStopPhrases: [String]? = nil
    /// Spoken phrases that close the whole Voice session through the
    /// existing Close teardown path. Nil follows the app language's
    /// built-ins; an empty list disables the category.
    var spokenEndConversationPhrases: [String]? = nil

    var resolvedSpokenStopPhrases: [String] {
        spokenStopPhrases ?? VoiceSpokenCommandDefaults.stopPhrases
    }

    var resolvedSpokenEndConversationPhrases: [String] {
        spokenEndConversationPhrases ?? VoiceSpokenCommandDefaults.endConversationPhrases
    }
    /// Nil decodes older preferences as the Hermes-hosted route.
    var transcriptionMode: VoiceTranscriptionMode? = nil
    /// Who speaks Classic voice replies. Nil is automatic
    /// (`VoiceSpeechOutput.resolved`): this iPhone unless the profile has
    /// its own ready Hermes voice.
    var speechOutput: VoiceSpeechOutput? = nil
    /// Opt-in Gemini Live voice mode (off by default; older blobs decode off).
    var geminiLiveEnabled: Bool = false
    /// Where Gemini Live's quick lookups search. Nil is automatic.
    var geminiLiveSearch: GeminiLiveSearchMode? = nil
    /// Gemini Live's prebuilt voice ("Kore", "Puck"…). Nil is Gemini's
    /// default voice.
    var geminiLiveVoice: String? = nil
    /// How much Gemini 4 Live thinks before it answers. Nil is the
    /// default (`GeminiLiveThinking.standard`).
    var geminiLiveThinking: GeminiLiveThinking? = nil
    /// Whether Gemini Live gets the Hermes host's memory. Nil is off.
    var geminiLiveMemory: Bool? = nil
    /// Whether Gemini Live speaks as the profile's SOUL.md persona. Nil is off.
    var geminiLivePersonality: Bool? = nil
    var qwenLiveEnabled: Bool = false
    /// Where Qwen Live's quick lookups search. Nil is automatic.
    var qwenLiveSearch: GeminiLiveSearchMode? = nil
    /// Qwen Live's prebuilt voice ("Tina", "Serena"…). Nil is Qwen's
    /// default voice.
    var qwenLiveVoice: String? = nil
    /// Whether Qwen Live gets the Hermes host's memory. Nil is off.
    var qwenLiveMemory: Bool? = nil
    /// Whether Qwen Live speaks as the profile's SOUL.md persona. Nil is off.
    var qwenLivePersonality: Bool? = nil
    /// Opt-in GPT-Live voice mode on the host's ChatGPT subscription (off by
    /// default; older blobs decode off). Never on together with Gemini Live.
    var gptLiveEnabled: Bool = false
    /// GPT-Live's voice ("cove", "ember"…). Nil is the host's configured voice
    /// (voice.gpt_live in the profile's config, "cove" by default).
    var gptLiveVoice: String? = nil
    /// Whether GPT-Live gets the Hermes host's memory. Nil is off.
    var gptLiveMemory: Bool? = nil
    /// Whether GPT-Live speaks as the profile's SOUL.md persona. Nil is off.
    var gptLivePersonality: Bool? = nil
    /// Who pays for GPT-Live calls. Nil is the ChatGPT subscription; the
    /// API key and Nous credits are only ever chosen in Settings, after a
    /// confirmation.
    var gptLiveBilling: GPTLiveBilling? = nil
    /// GPT-Live's voice on the API key ("marin", "cedar"…), which has its
    /// own voices. Nil is the host's (voice.gpt_live.voice).
    var gptLiveAPIVoice: String? = nil
    /// Whether a call Hermes places (#449) may run on the API key. Nil is
    /// off: such calls use the ChatGPT subscription.
    var gptLiveAPIHermesCalls: Bool? = nil
    /// GPT-Live's voice on Nous credits, from the API key's names. Nil is
    /// the host's (voice.gpt_live.voice).
    var gptLiveNousVoice: String? = nil
    /// Whether a call Hermes places may run on Nous credits: its own yes,
    /// never the API key's. Nil is off.
    var gptLiveNousHermesCalls: Bool? = nil
    /// Minutes an API-key or Nous-credits call may run before it ends itself. Nil is
    /// `GPTLiveAPICallLimit.defaultMinutes`; 0 is no limit.
    var gptLiveAPIMaxMinutes: Int? = nil

    var resolvedGPTLiveBilling: GPTLiveBilling { gptLiveBilling ?? .subscription }
    /// Opt-in Grok Live voice mode through the host's SuperGrok sign-in (off
    /// by default; older blobs decode off). Never on with another live mode.
    var grokLiveEnabled: Bool = false
    /// Whether Grok Live gets the Hermes host's memory. Nil is off.
    var grokLiveMemory: Bool? = nil
    /// Whether Grok Live speaks as the profile's SOUL.md persona. Nil is off.
    var grokLivePersonality: Bool? = nil
    /// Whether Local Live's fast model (agent mode) speaks as the profile's
    /// SOUL.md persona (issue 583). Nil is off.
    var localLivePersonality: Bool? = nil
    /// Opt-in Local Live voice mode: a live call through the user's own
    /// speech server, with Hermes answering each turn in the call's chat
    /// (off by default; older blobs decode off). Never on with another live mode.
    var localLiveEnabled: Bool = false
    /// Local Live in agent mode (Voice mode Live > Local): the host's fast
    /// model answers and hands the work to Hermes as jobs. Off is Classic's
    /// hands-free option on the speech server: one Hermes turn per
    /// utterance (older blobs decode off, so a call works as it did).
    var localLiveAgent: Bool = false
    /// Model for the Hermes sessions voice background jobs create. Nil keeps
    /// the profile's current model (the pre-existing behavior).
    var voiceJobModel: String? = nil
    var voiceJobProvider: String? = nil
    /// Reasoning effort for voice jobs ("none", "low", …). Nil keeps the
    /// profile default.
    var voiceJobReasoningEffort: String? = nil
    /// Whether live voice calls (Gemini Live, Qwen Live, GPT-Live, Grok Live) are saved to the Hermes
    /// host's session history. Nil is on.
    var saveVoiceCalls: Bool? = nil
    /// Whether Gemini Live, Qwen Live and Grok Live keep the microphone open while
    /// the model speaks on the loudspeaker or in the car, with echo
    /// cancellation. Nil is off (experimental).
    var liveVoiceSpeakerBargeIn: Bool? = nil
    /// How every live mode sounds (#290). Nil tone keeps the model's own.
    var liveVoiceTone: LiveVoiceTone? = nil
    /// Whether live models say "mm-hmm" while the user talks. Nil is on.
    var liveVoiceBackchannels: Bool? = nil
    /// Greeting when a live call connects. Nil is off; empty is a short
    /// greeting in the model's own words.
    var liveVoiceGreeting: String? = nil
    /// How much live models say. Nil is Default.
    var liveVoiceAnswerLength: LiveVoiceAnswerLength? = nil
    /// Whether live calls start asking before sending a request to Hermes
    /// (#451). Nil is off.
    var liveVoiceAskBeforeSending: Bool? = nil
    /// The user's own instructions for every live model, after Conduit's
    /// rules (issue 583). Nil is none.
    var liveVoiceExtraInstructions: String? = nil

    var liveVoiceStyle: LiveVoiceStyle {
        LiveVoiceStyle(
            tone: liveVoiceTone,
            backchannels: liveVoiceBackchannels ?? true,
            greeting: liveVoiceGreeting,
            answerLength: liveVoiceAnswerLength ?? .standard,
            asksBeforeSending: liveVoiceAskBeforeSending ?? false,
            extraInstructions: liveVoiceExtraInstructions
        )
    }

    var resolvedTranscriptionMode: VoiceTranscriptionMode {
        transcriptionMode ?? .hermes
    }

    /// Explicit zero-arg initializer: a custom `init(from:)` removes the
    /// synthesized memberwise/default initializer, and callers use
    /// `VoiceProfilePreferences()` then mutate fields.
    init() {}

    /// Missing keys decode to the field defaults so a stored blob that never
    /// wrote `continuousConversation` still yields ON (backward compatible).
    /// Synthesized Codable would throw `keyNotFound` for absent non-optional
    /// keys even when the property has a default value.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        outputMuted = try container.decodeIfPresent(Bool.self, forKey: .outputMuted) ?? false
        continuousConversation = try container.decodeIfPresent(Bool.self, forKey: .continuousConversation) ?? true
        continueWakeConversation = try container.decodeIfPresent(Bool.self, forKey: .continueWakeConversation) ?? false
        keepListeningWhenLocked = try? container.decodeIfPresent(Bool.self, forKey: .keepListeningWhenLocked)
        pushToTalk = try? container.decodeIfPresent(Bool.self, forKey: .pushToTalk)
        turnPause = try? container.decodeIfPresent(VoiceTurnPause.self, forKey: .turnPause)
        chatVoiceButton = try? container.decodeIfPresent(String.self, forKey: .chatVoiceButton)
        // A list that is still a built-in list as shipped follows the app
        // language now; a customized one is kept.
        spokenStopPhrases = try container.decodeIfPresent([String].self, forKey: .spokenStopPhrases)
            .flatMap { stored in
                VoiceSpokenCommands.isUncustomized(stored, legacy: [
                    VoiceSpokenCommands.previousDefaultStopPhrases,
                    VoiceSpokenCommands.legacyStopPhrases,
                ]) ? nil : stored
            }
        spokenEndConversationPhrases = try container.decodeIfPresent([String].self, forKey: .spokenEndConversationPhrases)
            .flatMap { stored in
                VoiceSpokenCommands.isUncustomized(stored, legacy: [
                    VoiceSpokenCommands.previousDefaultEndConversationPhrases,
                    VoiceSpokenCommands.legacyEndConversationPhrases,
                ]) ? nil : stored
            }
        transcriptionMode = try container.decodeIfPresent(VoiceTranscriptionMode.self, forKey: .transcriptionMode)
        // An unknown choice (a newer build's) is automatic.
        speechOutput = (try? container.decodeIfPresent(VoiceSpeechOutput.self, forKey: .speechOutput)) ?? nil
        geminiLiveEnabled = try container.decodeIfPresent(Bool.self, forKey: .geminiLiveEnabled) ?? false
        // An unknown mode (a newer build's) falls back to automatic rather
        // than failing the whole blob.
        geminiLiveSearch = (try? container.decodeIfPresent(GeminiLiveSearchMode.self, forKey: .geminiLiveSearch)) ?? nil
        geminiLiveVoice = (try? container.decodeIfPresent(String.self, forKey: .geminiLiveVoice)) ?? nil
        geminiLiveThinking = (try? container.decodeIfPresent(GeminiLiveThinking.self, forKey: .geminiLiveThinking)) ?? nil
        geminiLiveMemory = (try? container.decodeIfPresent(Bool.self, forKey: .geminiLiveMemory)) ?? nil
        geminiLivePersonality = (try? container.decodeIfPresent(Bool.self, forKey: .geminiLivePersonality)) ?? nil
        qwenLiveEnabled = try container.decodeIfPresent(Bool.self, forKey: .qwenLiveEnabled) ?? false
        // An unknown mode (a newer build's) falls back to automatic rather
        // than failing the whole blob.
        qwenLiveSearch = (try? container.decodeIfPresent(GeminiLiveSearchMode.self, forKey: .qwenLiveSearch)) ?? nil
        qwenLiveVoice = (try? container.decodeIfPresent(String.self, forKey: .qwenLiveVoice)) ?? nil
        qwenLiveMemory = (try? container.decodeIfPresent(Bool.self, forKey: .qwenLiveMemory)) ?? nil
        qwenLivePersonality = (try? container.decodeIfPresent(Bool.self, forKey: .qwenLivePersonality)) ?? nil
        gptLiveEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .gptLiveEnabled)) ?? false
        gptLiveVoice = (try? container.decodeIfPresent(String.self, forKey: .gptLiveVoice)) ?? nil
        gptLiveMemory = (try? container.decodeIfPresent(Bool.self, forKey: .gptLiveMemory)) ?? nil
        gptLivePersonality = (try? container.decodeIfPresent(Bool.self, forKey: .gptLivePersonality)) ?? nil
        // Anything unreadable (a newer build's value) is the subscription:
        // nothing ever turns into API billing by accident.
        gptLiveBilling = (try? container.decodeIfPresent(GPTLiveBilling.self, forKey: .gptLiveBilling)) ?? nil
        gptLiveAPIVoice = (try? container.decodeIfPresent(String.self, forKey: .gptLiveAPIVoice)) ?? nil
        gptLiveAPIHermesCalls = (try? container.decodeIfPresent(Bool.self, forKey: .gptLiveAPIHermesCalls)) ?? nil
        gptLiveNousVoice = (try? container.decodeIfPresent(String.self, forKey: .gptLiveNousVoice)) ?? nil
        gptLiveNousHermesCalls = (try? container.decodeIfPresent(Bool.self, forKey: .gptLiveNousHermesCalls)) ?? nil
        gptLiveAPIMaxMinutes = (try? container.decodeIfPresent(Int.self, forKey: .gptLiveAPIMaxMinutes)) ?? nil
        grokLiveEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .grokLiveEnabled)) ?? false
        grokLiveMemory = (try? container.decodeIfPresent(Bool.self, forKey: .grokLiveMemory)) ?? nil
        grokLivePersonality = (try? container.decodeIfPresent(Bool.self, forKey: .grokLivePersonality)) ?? nil
        localLiveEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .localLiveEnabled)) ?? false
        localLiveAgent = (try? container.decodeIfPresent(Bool.self, forKey: .localLiveAgent)) ?? false
        localLivePersonality = (try? container.decodeIfPresent(Bool.self, forKey: .localLivePersonality)) ?? nil
        voiceJobModel = try container.decodeIfPresent(String.self, forKey: .voiceJobModel)
        voiceJobProvider = try container.decodeIfPresent(String.self, forKey: .voiceJobProvider)
        voiceJobReasoningEffort = try container.decodeIfPresent(String.self, forKey: .voiceJobReasoningEffort)
        saveVoiceCalls = try? container.decodeIfPresent(Bool.self, forKey: .saveVoiceCalls)
        liveVoiceSpeakerBargeIn = try? container.decodeIfPresent(Bool.self, forKey: .liveVoiceSpeakerBargeIn)
        // An unknown tone (a newer build's) keeps the model's own.
        liveVoiceTone = try? container.decodeIfPresent(LiveVoiceTone.self, forKey: .liveVoiceTone)
        liveVoiceBackchannels = try? container.decodeIfPresent(Bool.self, forKey: .liveVoiceBackchannels)
        liveVoiceGreeting = try? container.decodeIfPresent(String.self, forKey: .liveVoiceGreeting)
        // An unknown length (a newer build's) is Default.
        liveVoiceAnswerLength = try? container.decodeIfPresent(LiveVoiceAnswerLength.self, forKey: .liveVoiceAnswerLength)
        liveVoiceAskBeforeSending = try? container.decodeIfPresent(Bool.self, forKey: .liveVoiceAskBeforeSending)
        liveVoiceExtraInstructions = (try? container.decodeIfPresent(String.self, forKey: .liveVoiceExtraInstructions)) ?? nil
    }

    /// What a voice job's `session.create` asks for: the chosen voice-job
    /// model, else the profile's current model; the chosen reasoning effort
    /// either way.
    func voiceJobSessionOptions(runtimeModel: String, runtimeProvider: String) -> (model: String?, provider: String?, reasoningEffort: String?) {
        let reasoning = voiceJobReasoningEffort.flatMap { $0.isEmpty ? nil : $0 }
        if let model = voiceJobModel, !model.isEmpty {
            return (model, voiceJobProvider.flatMap { $0.isEmpty ? nil : $0 }, reasoning)
        }
        return (
            runtimeModel.isEmpty ? nil : runtimeModel,
            runtimeProvider.isEmpty ? nil : runtimeProvider,
            reasoning
        )
    }
}

/// How long the user may pause in Classic voice before their turn ends and
/// goes to Hermes: on the phone, locked or not, in CarPlay and in calls from
/// Hermes. A held push-to-talk turn ends on release instead.
enum VoiceTurnPause: String, Codable, Equatable, CaseIterable {
    case standard
    case longer
    case longest

    var seconds: TimeInterval {
        switch self {
        case .standard: return VoiceConversationController.Configuration().trailingSilence
        case .longer: return 3.5
        case .longest: return 5
        }
    }

    var title: String {
        switch self {
        case .standard: return AppLocalization.string("Standard")
        case .longer: return AppLocalization.string("Longer", table: .voice)
        case .longest: return AppLocalization.string("Longest", table: .voice)
        }
    }
}

/// The user's choice for Gemini Live's quick lookups (weather, news, facts).
enum GeminiLiveSearchMode: String, Codable, Equatable, CaseIterable {
    /// The Hermes host's own web search when it has one, else Google Search.
    case automatic
    /// The Hermes host's web search backend (SearXNG, Firecrawl…).
    case hermes
    /// Gemini's built-in Google Search, metered by Google on its own quota.
    case google
    /// No web lookups; web questions become Hermes jobs.
    case off

    func resolved(hermesAvailable: Bool) -> GeminiLiveSearchSource {
        switch self {
        case .automatic: return hermesAvailable ? .hermes : .google
        case .hermes: return .hermes
        case .google: return .google
        case .off: return .none
        }
    }
}

/// "Keep phone awake during voice conversations": a device-wide choice
/// (not per profile) to stop auto-lock while a voice conversation is open.
enum VoiceScreenAwake {
    static let preferenceKey = "conduit.voice.keepScreenAwake"

    /// Auto-lock is held off while the setting is on and a voice
    /// conversation (classic, or a live mode: Gemini Live or GPT-Live) is
    /// on screen. Composer dictation holds it too while its microphone is
    /// open, setting or not (#3900): the person is talking to the phone,
    /// not touching it, and a lock mid-sentence ends the dictation.
    static func holdsScreenAwake(enabled: Bool, voiceSheetShown: Bool, liveSheetShown: Bool, dictating: Bool) -> Bool {
        dictating || (enabled && (voiceSheetShown || liveSheetShown))
    }
}

/// How hard the live call orb works the GPU (#432). It is a heavy
/// Metal shader, so frames are spent only where they show: 60 fps while the
/// assistant speaks, 30 the rest of the call, 30 throughout in Low Power
/// Mode, and a still frame when the user turns the motion off, Reduce Motion
/// is on, or the phone runs hot.
enum LiveVoiceOrbPower {
    /// "Animate the call orb": a device-wide choice (not per profile).
    static let preferenceKey = "conduit.voice.animateCallOrb"

    static func animates(
        requested: Bool,
        enabled: Bool,
        reduceMotion: Bool,
        thermalState: ProcessInfo.ThermalState
    ) -> Bool {
        guard requested, enabled, !reduceMotion else { return false }
        switch thermalState {
        case .serious, .critical: return false
        case .nominal, .fair: return true
        // A state iOS adds later is most likely hotter still.
        @unknown default: return false
        }
    }

    static func framesPerSecond(speaking: Bool, lowPowerMode: Bool) -> Int {
        speaking && !lowPowerMode ? 60 : 30
    }
}

/// Read Aloud playback speed: a device-wide choice (not per profile) for the
/// speaker button under replies. Voice conversations always play at 1x.
enum ReadAloudSpeed: Double, CaseIterable, Identifiable {
    case normal = 1.0
    case fast = 1.25
    case faster = 1.5
    case fastest = 1.75
    case double = 2.0

    static let preferenceKey = "conduit.voice.readAloudSpeed"

    var id: Double { rawValue }
    var rate: Float { Float(rawValue) }

    /// "1x", "1.25x", …, the same in every locale like the speed labels of
    /// system media players.
    var label: String {
        String(format: "%gx", locale: Locale(identifier: "en_US_POSIX"), rawValue)
    }

    /// The choice nearest a rate, for showing a rate that came from
    /// elsewhere.
    static func closest(to rate: Float) -> ReadAloudSpeed {
        allCases.min { abs($0.rate - rate) < abs($1.rate - rate) } ?? .normal
    }

    /// The stored choice; anything missing or unrecognised reads as 1x.
    static func current(defaults: UserDefaults = .standard) -> ReadAloudSpeed {
        ReadAloudSpeed(rawValue: defaults.double(forKey: preferenceKey)) ?? .normal
    }
}

/// Read replies aloud (notifier issue 674): the open chat's replies are read
/// as they stream, whatever way the message was sent, and a group room's
/// new messages one after another. A device-wide choice like the speed;
/// off by default, when only the speaker button under a reply reads it.
enum ReadRepliesAloud {
    static let preferenceKey = "conduit.voice.readRepliesAloud"

    static func isOn(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: preferenceKey)
    }
}

/// A prebuilt Gemini Live voice: its API name and Google's one-word
/// description of how it sounds.
struct GeminiLiveVoice: Equatable, Identifiable {
    let name: String
    let style: String

    var id: String { name }

    /// Google's prebuilt voices for native-audio models, in Google's order.
    /// Computed so the descriptions follow the current app language.
    static var all: [GeminiLiveVoice] {
        [
            GeminiLiveVoice(name: "Zephyr", style: AppLocalization.string("Bright", table: .voice)),
            GeminiLiveVoice(name: "Puck", style: AppLocalization.string("Upbeat", table: .voice)),
            GeminiLiveVoice(name: "Charon", style: AppLocalization.string("Informative", table: .voice)),
            GeminiLiveVoice(name: "Kore", style: AppLocalization.string("Firm", table: .voice)),
            GeminiLiveVoice(name: "Fenrir", style: AppLocalization.string("Excitable", table: .voice)),
            GeminiLiveVoice(name: "Leda", style: AppLocalization.string("Youthful", table: .voice)),
            GeminiLiveVoice(name: "Orus", style: AppLocalization.string("Firm", table: .voice)),
            GeminiLiveVoice(name: "Aoede", style: AppLocalization.string("Breezy", table: .voice)),
            GeminiLiveVoice(name: "Callirrhoe", style: AppLocalization.string("Easy-going", table: .voice)),
            GeminiLiveVoice(name: "Autonoe", style: AppLocalization.string("Bright", table: .voice)),
            GeminiLiveVoice(name: "Enceladus", style: AppLocalization.string("Breathy", table: .voice)),
            GeminiLiveVoice(name: "Iapetus", style: AppLocalization.string("Clear")),
            GeminiLiveVoice(name: "Umbriel", style: AppLocalization.string("Easy-going", table: .voice)),
            GeminiLiveVoice(name: "Algieba", style: AppLocalization.string("Smooth", table: .voice)),
            GeminiLiveVoice(name: "Despina", style: AppLocalization.string("Smooth", table: .voice)),
            GeminiLiveVoice(name: "Erinome", style: AppLocalization.string("Clear")),
            GeminiLiveVoice(name: "Algenib", style: AppLocalization.string("Gravelly", table: .voice)),
            GeminiLiveVoice(name: "Rasalgethi", style: AppLocalization.string("Informative", table: .voice)),
            GeminiLiveVoice(name: "Laomedeia", style: AppLocalization.string("Upbeat", table: .voice)),
            GeminiLiveVoice(name: "Achernar", style: AppLocalization.string("Soft", table: .voice)),
            GeminiLiveVoice(name: "Alnilam", style: AppLocalization.string("Firm", table: .voice)),
            GeminiLiveVoice(name: "Schedar", style: AppLocalization.string("Even", table: .voice)),
            GeminiLiveVoice(name: "Gacrux", style: AppLocalization.string("Mature", table: .voice)),
            GeminiLiveVoice(name: "Pulcherrima", style: AppLocalization.string("Forward", table: .voice)),
            GeminiLiveVoice(name: "Achird", style: AppLocalization.string("Friendly", table: .voice)),
            GeminiLiveVoice(name: "Zubenelgenubi", style: AppLocalization.string("Casual", table: .voice)),
            GeminiLiveVoice(name: "Vindemiatrix", style: AppLocalization.string("Gentle")),
            GeminiLiveVoice(name: "Sadachbia", style: AppLocalization.string("Lively", table: .voice)),
            GeminiLiveVoice(name: "Sadaltager", style: AppLocalization.string("Knowledgeable", table: .voice)),
            GeminiLiveVoice(name: "Sulafat", style: AppLocalization.string("Warm", table: .voice)),
        ]
    }
}

/// How long a GPT-Live call billed by its length may run (#559).
enum GPTLiveAPICallLimit {
    static let defaultMinutes = 20
    /// The longest limit Conduit honours; anything above is a stored value
    /// it can't trust (and would overflow as seconds).
    static let maximumMinutes = 24 * 60
    /// The choices Settings offers; 0 is no limit.
    static let choices = [5, 10, 20, 30, 60, 0]

    static func minutes(_ stored: Int?) -> Int {
        guard let stored, (0...maximumMinutes).contains(stored) else { return defaultMinutes }
        return stored
    }

    static func duration(_ stored: Int?) -> Duration? {
        let minutes = minutes(stored)
        return minutes == 0 ? nil : .seconds(minutes * 60)
    }
}

/// A GPT-Live voice: the name the host sends to GPT-Live, and how it sounds.
/// The names are ChatGPT's voices; a voice the account doesn't have is
/// refused by GPT-Live when the call starts. Codex's endpoint answers such a
/// call's offer and then never connects it, so the call fails to start
/// rather than speaking with another voice (probed on a ChatGPT plan,
/// issue 2388).
struct GPTLiveVoice: Equatable, Identifiable {
    let name: String
    let style: String

    var id: String { name }

    /// Computed so the descriptions follow the current app language.
    static var all: [GPTLiveVoice] {
        [
            GPTLiveVoice(name: "arbor", style: AppLocalization.string("Easy-going", table: .voice)),
            GPTLiveVoice(name: "breeze", style: AppLocalization.string("Animated", table: .voice)),
            GPTLiveVoice(name: "cove", style: AppLocalization.string("Composed", table: .voice)),
            GPTLiveVoice(name: "ember", style: AppLocalization.string("Confident", table: .voice)),
            GPTLiveVoice(name: "juniper", style: AppLocalization.string("Upbeat", table: .voice)),
            GPTLiveVoice(name: "maple", style: AppLocalization.string("Cheerful", table: .voice)),
            GPTLiveVoice(name: "sol", style: AppLocalization.string("Savvy", table: .voice)),
            GPTLiveVoice(name: "spruce", style: AppLocalization.string("Calm", table: .voice)),
            GPTLiveVoice(name: "vale", style: AppLocalization.string("Bright", table: .voice)),
            // ChatGPT's Korean voices (issue 2388). They speak the call's
            // language like the others: the briefing's language rule decides
            // it, not the voice.
            GPTLiveVoice(name: "haetsal", style: AppLocalization.string("Korean", table: .voice)),
            GPTLiveVoice(name: "hanul", style: AppLocalization.string("Korean", table: .voice)),
        ]
    }

    /// The public GPT-Live API's voices (an API-key call), as Hermes lists
    /// them. A voice GPT-Live doesn't have is refused when the call starts.
    static let apiNames = [
        "marin", "cedar", "quartz", "ripple", "vesper", "willow", "stone",
        "gleam", "meridian", "bossa", "tempo", "beacon", "delta", "cinder",
        "nuri", "juni", "flitz", "brise", "sillage", "nira", "harema", "shida", "noeul",
    ]

    /// The name as shown in the picker ("Cove · Composed").
    var label: String { "\(Self.displayName(name)) · \(style)" }

    /// A voice's name as the picker shows it ("cove" → "Cove"); a custom
    /// voice's ID as it is.
    static func displayName(_ name: String) -> String {
        isCustom(name) ? name : name.prefix(1).uppercased() + name.dropFirst()
    }

    /// Whether this is the ID of a voice made in the user's own OpenAI
    /// account (desktop issue 2301), as the notifier takes one.
    static func isCustom(_ name: String) -> Bool {
        name.range(of: "^voice_[A-Za-z0-9_-]{1,64}$", options: .regularExpression) == name.startIndex..<name.endIndex
    }
}

/// What a Gemini Live session actually searches with.
enum GeminiLiveSearchSource: Equatable {
    case hermes
    case google
    /// Grok Live's own web_search and x_search, run by xAI (#598).
    case grok
    case none
}

enum VoiceTranscriptionMode: String, Codable, Equatable {
    case hermes
    case appleOnDevice
    /// The user's own speech server (voice.speech_server), reached through
    /// the notifier's relay on the Hermes host.
    case speechServer
}

enum AppleSpeechRecognitionAvailability: Equatable {
    case ready(localeIdentifier: String)
    case permissionRequired(localeIdentifier: String)
    case permissionDenied
    case unsupported(localeIdentifier: String)

    var canAttemptRecognition: Bool {
        switch self {
        case .ready, .permissionRequired: return true
        case .permissionDenied, .unsupported: return false
        }
    }

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .ready: return AppLocalization.string("Ready")
        case .permissionRequired: return AppLocalization.string("Permission required", table: .voice)
        case .permissionDenied: return AppLocalization.string("Permission denied", table: .voice)
        case .unsupported: return AppLocalization.string("Unavailable")
        }
    }

    var localeIdentifier: String? {
        switch self {
        case .ready(let identifier), .permissionRequired(let identifier), .unsupported(let identifier): return identifier
        case .permissionDenied: return nil
        }
    }
}

struct PendingVoiceIntent: Equatable {
    var profile: String?
    var startsFreshConversation: Bool
    var source: Source
    /// Wall-clock deadline metadata (tests / identity). The actual timeout
    /// wait uses `externalLaunchElapsedDeadline` so a backward clock step
    /// cannot extend the Siri budget.
    var externalLaunchDeadline: Date? = nil
    /// Monotonic elapsed deadline armed at enqueue. Authoritative for the
    /// deadline waiter; nil for requests with no external budget.
    var externalLaunchElapsedDeadline: ContinuousClock.Instant? = nil

    /// The screenshot (and optional question) of an Ask Hermes About
    /// Screen launch; nil for every other source.
    var screenQuestion: ScreenQuestionRequest? = nil

    /// Another combined dashboard `profile` is on, when Siri or the screen
    /// question named one of its profiles; nil for the dashboard in use.
    /// Siri's call starts there in place when it can, else Conduit switches
    /// there first (`handledVoiceLaunchOnFarDashboard`).
    var dashboardID: UUID? = nil

    /// A call the user started with Siri (issue 3421): its open owns the
    /// call's cleanup fence (`hermesCallOpenGeneration`), so a hang up
    /// during the open ends only what this open started.
    var callGeneration: UUID? = nil

    /// `newCall`: the sidebar's New voice call, never attached to a chat.
    /// `screenQuestion`: the Ask Hermes About Screen action.
    /// `hermesCall`: Talk on a "Hermes wants to talk" notification (#449),
    /// in the job's chat it opened.
    enum Source: String, Equatable { case composer, wakePhrase, siri, newCall, screenQuestion, hermesCall }

    /// A wake phrase whose profile has Start a new conversation off
    /// (Settings > Voice > Wake phrase) continues the chat open last, as the
    /// chat's voice button does (issue 2416).
    var continuesOpenChat: Bool { source == .wakePhrase && !startsFreshConversation }

    /// A live call this starts works in the open chat: one started from the
    /// chat's voice button, for a screenshot's chat, answering a call from
    /// Hermes in its chat, or a wake phrase set to continue.
    var liveCallStartsInOpenChat: Bool {
        switch source {
        case .composer, .screenQuestion, .hermesCall: return true
        case .wakePhrase: return continuesOpenChat
        case .siri, .newCall: return false
        }
    }

    /// In a saved call's row, this picks that call up rather than starting
    /// another: the chat's voice button, and a wake phrase set to continue.
    var resumesOpenChatCall: Bool { source == .composer || continuesOpenChat }

    /// Whether a live call this starts on `targetProfile` works in the chat
    /// open on `activeProfile`: never for another profile's call (a phrase
    /// bound to another profile switches to it and stands alone).
    func liveCallStartsInOpenChat(targetProfile: String, activeProfile: String) -> Bool {
        liveCallStartsInOpenChat && targetProfile == activeProfile
    }

    /// Whether this resumes the open chat's saved call on `targetProfile`.
    func resumesOpenChatCall(targetProfile: String, activeProfile: String) -> Bool {
        resumesOpenChatCall && targetProfile == activeProfile
    }
}

/// How the chat opened by Ask Hermes About Screen takes the question.
enum ScreenQuestionStart: String, Codable, Equatable, CaseIterable {
    case voice
    case keyboard
}

/// One image handed to Conduit by the Ask Hermes About Screen action. It
/// waits on a chat until the next question is sent there.
struct ScreenQuestionRequest: Equatable {
    var attachment: Attachment
    /// A question that came with the image; it is sent at once.
    var question: String?
    /// nil starts voice, falling back to the keyboard when voice can't start.
    var startWith: ScreenQuestionStart?
    /// When the action ran, before Conduit came to the foreground: the
    /// recent-chat rule measures from here.
    var enqueuedAt: Date
    /// The shortcut's Chat option asked for a new chat instead of the
    /// recent one.
    var startsNewChat = false
}

/// What became of words spoken to steer a running Hermes turn.
enum VoiceSteerOutcome: Equatable {
    /// Hermes took them into the running turn.
    case steered
    /// No turn was running: the words should go out as a new turn.
    case noRunningTurn
    /// The steer was refused or failed; the running turn carries on
    /// without it.
    case failed
}

/// AppState emits these from its authoritative Hermes socket event path. Voice
/// consumers never need to scrape visible message rows or streaming text.
enum VoiceAssistantEvent: Equatable {
    case started(sessionID: String)
    case delta(sessionID: String, text: String)
    /// Seals one speech segment, but leaves the Hermes turn running.
    case interim(sessionID: String, text: String, alreadyStreamed: Bool)
    case completed(sessionID: String, content: String?, alreadyShown: Bool = false)
    case failed(sessionID: String, message: String)
    case interrupted(sessionID: String)

    var sessionID: String {
        switch self {
        case let .started(sessionID), let .delta(sessionID, _), let .interim(sessionID, _, _),
             let .completed(sessionID, _, _), let .failed(sessionID, _), let .interrupted(sessionID):
            return sessionID
        }
    }
}

struct VoiceConversationTranscriptEntry: Identifiable, Equatable {
    enum Speaker: Equatable {
        case user
        case assistant
    }

    let id: UUID
    let speaker: Speaker
    var text: String
    /// Cards a live model showed at this point of a saved call.
    var cards: [RichCard] = []

    init(id: UUID = UUID(), speaker: Speaker, text: String, cards: [RichCard] = []) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.cards = cards
    }
}

struct VoiceCapturedAudio: Equatable {
    var wavData: Data
    var pcm16Data: Data
    var sampleRate: Double
    var duration: TimeInterval

    var dataURL: String {
        "data:audio/wav;base64," + wavData.base64EncodedString()
    }
}

enum VoiceCaptureEvent: Equatable {
    /// Raw converted microphone peak. `generation` identifies the
    /// input-tap/rendering lifetime that produced the frame, so the
    /// controller can drop events queued before a pause/stop/restart: a
    /// frame is valid only for the generation that produced it.
    case level(Float, date: Date, generation: UInt64)
    /// `generation` identifies the capture runtime the interruption belongs
    /// to, so a queued interruption observed for a torn-down generation can
    /// never fail a later capture (the controller rejects foreign
    /// generations before applying the interrupted-failure semantics).
    case interrupted(generation: UInt64)
    case routeChanged
}

enum VoiceAudioError: LocalizedError, Equatable {
    case microphonePermissionDenied
    case noAudioCaptured
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied: return SystemSettings.worded(
            iPhone: AppLocalization.string("Conduit needs the microphone for voice. Allow it in iPhone Settings > Conduit.", table: .voice),
            iPad: AppLocalization.string("Conduit needs the microphone for voice. Allow it in iPad Settings > Conduit.", table: .voice),
            mac: AppLocalization.string("Conduit needs the microphone for voice. Allow it in System Settings → Privacy & Security → Microphone.", table: .voice)
        )
        case .noAudioCaptured: return AppLocalization.string("No speech was captured.")
        case .unavailable(let detail): return detail
        }
    }
}

struct VoiceProviderTestResult: Equatable {
    var passed: Bool
    var message: String

    static func success(_ message: String) -> Self {
        Self(passed: true, message: message)
    }

    static func failure(_ message: String) -> Self {
        Self(passed: false, message: message)
    }
}

@MainActor
protocol AudioCaptureService: AnyObject {
    var events: AsyncStream<VoiceCaptureEvent> { get }
    /// Monotonic identity of the currently installed input-tap/rendering
    /// lifetime. Bumped whenever the tap is torn down or reinstalled; level
    /// events carry the generation that produced them so stale frames from
    /// a previous generation can be rejected.
    var captureGeneration: UInt64 { get }
    func requestPermission() async -> Bool
    func startListening(includePreRoll: Bool) throws
    func beginBargeInMonitoring() throws
    func pause()
    /// Silences capture for assistant playback without releasing the
    /// microphone, so listening can reopen while Conduit is in the
    /// background. Starting, resuming, pausing, or stopping capture ends it.
    func holdForPlayback()
    var isHeldForPlayback: Bool { get }
    func resume() throws
    func finishUtterance() throws -> VoiceCapturedAudio
    func stop()
    /// PCM16 recorded so far in the open utterance (pre-roll included), at
    /// `VoiceAudioSessionConfiguration.capture.outputSampleRate`. Live
    /// transcription reads it as it grows; empty when none is open.
    var recordedPCM16: Data { get }
}

extension AudioCaptureService {
    /// Captures that can't expose the open utterance just never stream it.
    var recordedPCM16: Data { Data() }
}

/// Words recognized while the user is still speaking: microphone PCM goes
/// in as it is recorded, partial text comes out, and `finish()` returns the
/// final transcript, or nil when the recording's upload must be used.
@MainActor
protocol VoiceLiveTranscription: AnyObject {
    func push(_ pcm16: Data)
    func finish() async -> String?
    func cancel()
}

/// A gateway that can transcribe while the user speaks. Nil when this
/// Hermes has no live speech-to-text for the profile.
@MainActor
protocol VoiceLiveTranscriptionGateway: AnyObject {
    func openLiveTranscription(
        sampleRate: Double,
        onPartial: @escaping @MainActor (String) -> Void
    ) async -> VoiceLiveTranscription?
}

@MainActor
protocol DeviceSpeechTranscriptionService: AnyObject {
    func requestPermission() async -> Bool
    func transcribe(_ audio: VoiceCapturedAudio) async throws -> String
    func cancel()
}

@MainActor
protocol SpeechPlaybackService: AnyObject {
    var isPlaying: Bool { get }
    /// Which audio-session ownership playback claims while it plays.
    /// Conversation playback joins the capture-owned session; standalone
    /// flows (Read Aloud, provider tests) own the session alone.
    var ownershipIntent: VoiceAudioIntent { get set }
    /// Called, on a later main-actor turn, when something takes the
    /// microphone while this playback holds the session (composer
    /// dictation, a voice message, a call): the owner then stops, so the
    /// microphone never hears it. Read Aloud sets it; conversations, whose
    /// own capture is what arrives, leave it nil (issue 1770).
    var onTakenOverByCapture: (@MainActor () -> Void)? { get set }
    /// Speed applied to the next stream or clip; 1.0 is normal speed.
    var playbackRate: Float { get set }
    func start(sampleRate: Double) throws
    func enqueuePCM16(_ data: Data, sampleRate: Double) throws -> Int
    func playEncodedAudioData(_ data: Data) async throws
    func finish() throws
    func drain() async
    /// The last stream's audio was given up on before all of it played.
    var cutShort: Bool { get }
    func stop()
    /// Holds the current audio in place (Now Playing pause, #373). Returns
    /// false when nothing is playing that can be paused; a stream whose
    /// engine a route change just stopped still pauses. Scheduled and newly
    /// enqueued audio waits until `resume()`.
    func pause() -> Bool
    func resume()
    /// Whether audio is currently held by `pause()`. A route change keeps
    /// it (the fresh engine starts paused); a stream that settles clears it
    /// even though nobody resumed.
    var isPaused: Bool { get }
    /// Builds every stream so `changeRate` can retime it while it plays
    /// (Read Aloud's player, #759). Off for conversations, which keep the
    /// plain graph.
    var keepsRateAdjustable: Bool { get set }
    /// Retimes the audio already playing as well as the next stream.
    func changeRate(_ rate: Float)
    /// Holds the audio session as this service's `ownershipIntent` while
    /// nothing plays, so the gap between one stream's end and the next's
    /// start doesn't deactivate it (other audio coming back up, Now Playing
    /// lost; issue 2148). Returns the release, safe to call more than once;
    /// nil when the session can't be held.
    func holdSession(onTakenOver: (@MainActor () -> Void)?) -> (@MainActor () -> Void)?
}

extension SpeechPlaybackService {
    var cutShort: Bool { false }

    /// Services that never give way keep playing.
    var onTakenOverByCapture: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }

    /// Services without a speed control play at normal speed.
    var playbackRate: Float {
        get { 1 }
        set {}
    }

    /// Services without pause support refuse it; the caller keeps playing.
    func pause() -> Bool { false }
    func resume() {}
    var isPaused: Bool { false }

    /// Services that cannot retime live apply the rate from the next stream.
    var keepsRateAdjustable: Bool {
        get { false }
        set {}
    }

    func changeRate(_ rate: Float) { playbackRate = rate }

    /// Services that don't own an audio session hold nothing.
    func holdSession(onTakenOver: (@MainActor () -> Void)?) -> (@MainActor () -> Void)? { nil }
}

@MainActor
protocol WakeWordService: AnyObject {
    var isArmed: Bool { get }
    func arm() throws
    func disarm()
}

@MainActor
protocol VoiceSpeechStream: AnyObject {
    func append(_ text: String) async throws
    func finish() async throws -> Bool
    func cancel()
}

@MainActor
protocol VoiceGatewayService: AnyObject {
    var profile: String { get }
    func transcribe(_ audio: VoiceCapturedAudio) async throws -> String
    func openSpeechStream(
        onStart: @escaping @MainActor (Double) throws -> Void,
        onPCM16: @escaping @MainActor (Data, Double) throws -> Void,
        onEncodedAudio: @escaping @MainActor (Data) async throws -> Void
    ) async throws -> VoiceSpeechStream
}

/// Gemini Live's Thinking setting. Without thinking Gemini 4 Live answers
/// most requests itself instead of handing them to Hermes (notifier issue
/// 1292: 25% of turns delegated against GPT-Live's 42%), so calls think
/// at High by default, the level Google's tool-use score comes from (Eric,
/// 2026-12-03). Off is its fast mode.
enum GeminiLiveThinking: String, Codable, CaseIterable, Sendable {
    case off, low, medium, high

    static let standard: GeminiLiveThinking = .high

    /// What the call's setup asks for; nil is no thinking level.
    var level: GeminiLiveProtocol.ThinkingLevel? {
        switch self {
        case .off: return nil
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        }
    }
}
