//
//  VoiceSettingsView.swift
//  Conduit
//

import AVFoundation
import SwiftUI
import UIKit

struct VoiceSettingsRoute: View {
    @StateObject private var service: HermesVoiceConfigurationService
    /// The active VoiceConversationController, observed so the Record ASR
    /// input meter tracks live capture without polling or a second capture
    /// service.
    @ObservedObject var conversationController: VoiceConversationController
    let actions: VoiceSettingsActions
    let voiceEnabled: Bool
    let transcriptionMode: VoiceTranscriptionMode
    let transcriptionModeChosen: Bool
    let speechOutput: VoiceSpeechOutput?
    let appleSpeechAvailability: AppleSpeechRecognitionAvailability
    let continuousConversation: Bool
    let spokenStopPhrases: [String]
    let spokenEndConversationPhrases: [String]
    let setVoiceEnabled: (Bool) async -> Bool
    let setTranscriptionMode: (VoiceTranscriptionMode) async -> Bool
    let setSpeechOutput: (VoiceSpeechOutput) async -> Bool
    let setContinuousConversation: (Bool) async -> Bool
    let setStopPhrases: ([String]) -> Bool
    let setEndConversationPhrases: ([String]) -> Bool
    let geminiLive: GeminiLiveSettingsModel?
    let qwenLive: GeminiLiveSettingsModel?
    let gptLive: GPTLiveSettingsModel?
    let grokLive: GrokLiveSettingsModel?
    let localLive: LocalLiveSettingsModel?
    let liveStyle: LiveVoiceStyleSettingsModel?
    let voiceJobs: VoiceJobModelSettingsModel?
    let voiceReplies: VoiceReplyModelSettingsModel?
    let wake: WakePhraseSettingsModel?
    let lockedListening: VoiceLockedListeningSettingsModel?
    let pushToTalk: VoicePushToTalkSettingsModel?
    let turnPause: VoiceTurnPauseSettingsModel?
    let chatVoiceButton: ChatVoiceButtonSettingsModel?
    let speakerTalkOver: VoiceSpeakerTalkOverSettingsModel?
    let callSaves: VoiceCallSaveStatusModel?
    /// Set when the host lets Hermes change settings: shows the choice and
    /// shares a new one.
    let agentSettingsChanged: (() -> Void)?
    /// The profile's name as the rest of the app shows it. This sheet has
    /// no AppState, so the host resolves it.
    let profileName: String?
    /// Whether Conduit's connection to Hermes is up, from the host.
    let hermesConnected: Bool

    init(
        bridge: DashboardTicketBridge,
        profile: String,
        profileParameter: @escaping @MainActor () -> String = { "profile" },
        answers: KeptAnswers? = nil,
        profileName: String? = nil,
        hermesConnected: Bool = false,
        conversationController: VoiceConversationController,
        actions: VoiceSettingsActions,
        voiceEnabled: Bool,
        transcriptionMode: VoiceTranscriptionMode,
        transcriptionModeChosen: Bool = false,
        speechOutput: VoiceSpeechOutput? = nil,
        appleSpeechAvailability: AppleSpeechRecognitionAvailability,
        continuousConversation: Bool = true,
        spokenStopPhrases: [String] = VoiceSpokenCommandDefaults.stopPhrases,
        spokenEndConversationPhrases: [String] = VoiceSpokenCommandDefaults.endConversationPhrases,
        setVoiceEnabled: @escaping (Bool) async -> Bool,
        setTranscriptionMode: @escaping (VoiceTranscriptionMode) async -> Bool,
        setSpeechOutput: @escaping (VoiceSpeechOutput) async -> Bool = { _ in false },
        setContinuousConversation: @escaping (Bool) async -> Bool = { _ in true },
        setStopPhrases: @escaping ([String]) -> Bool = { _ in true },
        setEndConversationPhrases: @escaping ([String]) -> Bool = { _ in true },
        geminiLive: GeminiLiveSettingsModel? = nil,
        qwenLive: GeminiLiveSettingsModel? = nil,
        gptLive: GPTLiveSettingsModel? = nil,
        grokLive: GrokLiveSettingsModel? = nil,
        localLive: LocalLiveSettingsModel? = nil,
        liveStyle: LiveVoiceStyleSettingsModel? = nil,
        voiceJobs: VoiceJobModelSettingsModel? = nil,
        voiceReplies: VoiceReplyModelSettingsModel? = nil,
        wake: WakePhraseSettingsModel? = nil,
        lockedListening: VoiceLockedListeningSettingsModel? = nil,
        pushToTalk: VoicePushToTalkSettingsModel? = nil,
        turnPause: VoiceTurnPauseSettingsModel? = nil,
        chatVoiceButton: ChatVoiceButtonSettingsModel? = nil,
        speakerTalkOver: VoiceSpeakerTalkOverSettingsModel? = nil,
        callSaves: VoiceCallSaveStatusModel? = nil,
        agentSettingsChanged: (() -> Void)? = nil
    ) {
        self.profileName = profileName
        self.hermesConnected = hermesConnected
        self.agentSettingsChanged = agentSettingsChanged
        self.geminiLive = geminiLive
        self.qwenLive = qwenLive
        self.gptLive = gptLive
        self.grokLive = grokLive
        self.localLive = localLive
        self.liveStyle = liveStyle
        self.voiceJobs = voiceJobs
        self.voiceReplies = voiceReplies
        self.wake = wake
        self.lockedListening = lockedListening
        self.pushToTalk = pushToTalk
        self.turnPause = turnPause
        self.chatVoiceButton = chatVoiceButton
        self.speakerTalkOver = speakerTalkOver
        self.callSaves = callSaves
        _service = StateObject(wrappedValue: HermesVoiceConfigurationService(
            bridge: bridge, profile: profile, profileParameter: profileParameter, answers: answers
        ))
        _conversationController = ObservedObject(wrappedValue: conversationController)
        self.actions = actions
        self.voiceEnabled = voiceEnabled
        self.transcriptionMode = transcriptionMode
        self.transcriptionModeChosen = transcriptionModeChosen
        self.speechOutput = speechOutput
        self.appleSpeechAvailability = appleSpeechAvailability
        self.continuousConversation = continuousConversation
        self.spokenStopPhrases = spokenStopPhrases
        self.spokenEndConversationPhrases = spokenEndConversationPhrases
        self.setVoiceEnabled = setVoiceEnabled
        self.setTranscriptionMode = setTranscriptionMode
        self.setSpeechOutput = setSpeechOutput
        self.setContinuousConversation = setContinuousConversation
        self.setStopPhrases = setStopPhrases
        self.setEndConversationPhrases = setEndConversationPhrases
    }

    var body: some View {
        VoiceSettingsView(
            service: service,
            profileName: profileName,
            hermesConnected: hermesConnected,
            conversationController: conversationController,
            actions: actions,
            voiceEnabled: voiceEnabled,
            transcriptionMode: transcriptionMode,
            transcriptionModeChosen: transcriptionModeChosen,
            speechOutput: speechOutput,
            appleSpeechAvailability: appleSpeechAvailability,
            continuousConversation: continuousConversation,
            spokenStopPhrases: spokenStopPhrases,
            spokenEndConversationPhrases: spokenEndConversationPhrases,
            setVoiceEnabled: setVoiceEnabled,
            setTranscriptionMode: setTranscriptionMode,
            setSpeechOutput: setSpeechOutput,
            setContinuousConversation: setContinuousConversation,
            setStopPhrases: setStopPhrases,
            setEndConversationPhrases: setEndConversationPhrases,
            geminiLive: geminiLive,
            qwenLive: qwenLive,
            gptLive: gptLive,
            grokLive: grokLive,
            localLive: localLive,
            liveStyle: liveStyle,
            voiceJobs: voiceJobs,
            voiceReplies: voiceReplies,
            wake: wake,
            lockedListening: lockedListening,
            pushToTalk: pushToTalk,
            turnPause: turnPause,
            chatVoiceButton: chatVoiceButton,
            speakerTalkOver: speakerTalkOver,
            callSaves: callSaves,
            agentSettingsChanged: agentSettingsChanged
        )
    }
}

struct VoiceSettingsActions {
    var runASRTest: (() async -> VoiceProviderTestResult)?
    var runTTSTest: (() async -> VoiceProviderTestResult)?

    init(
        runASRTest: (() async -> VoiceProviderTestResult)? = nil,
        runTTSTest: (() async -> VoiceProviderTestResult)? = nil
    ) {
        self.runASRTest = runASRTest
        self.runTTSTest = runTTSTest
    }
}

/// A profile-scoped route. It is usable as a NavigationStack destination or
/// standalone in a sheet; the host app supplies live-audio test closures after
/// it has built the active VoiceConversationController.
struct VoiceSettingsView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject var service: HermesVoiceConfigurationService
    /// Observed so the Record ASR meter tracks the active controller's raw
    /// microphone level (issue #130): a moving meter proves capture works
    /// and localizes detection failures to the VAD/provider boundary.
    @ObservedObject var conversationController: VoiceConversationController
    var actions = VoiceSettingsActions()
    let setVoiceEnabled: (Bool) async -> Bool
    let setTranscriptionMode: (VoiceTranscriptionMode) async -> Bool
    let setSpeechOutput: (VoiceSpeechOutput) async -> Bool
    let setContinuousConversation: (Bool) async -> Bool

    @State private var values: [String: String] = [:]
    @State private var savingField: String?
    /// The address typed into the OpenAI-compatible card before OpenAI
    /// speech is picked; nil while that card isn't asking for one.
    @State private var voiceServerDraft: String?
    /// Hermes' error for the last failed address save, shown under the field.
    @State private var voiceServerSaveError: String?
    @State private var testStatus: String?
    @State private var isRunningTest = false
    @State private var isRecordingASRTest = false
    @State private var voiceEnabled: Bool
    @State private var transcriptionMode: VoiceTranscriptionMode
    /// Who speaks replies as saved; nil is automatic.
    @State private var speechOutputChoice: VoiceSpeechOutput?
    /// The saved choice as the host last rendered it, so a profile switch
    /// or a choice made elsewhere shows here too.
    let savedSpeechOutput: VoiceSpeechOutput?
    @State private var appleSpeechAvailability: AppleSpeechRecognitionAvailability
    @State private var continuousConversation: Bool
    /// Whether the profile has a saved speech-to-text choice. Turning voice
    /// on picks "On this iPhone" only when it doesn't.
    @State private var transcriptionModeChosen: Bool
    /// The saved preference as the host last rendered it, so a choice made
    /// elsewhere while this page is open is kept too.
    let savedTranscriptionModeChosen: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var voiceMode: VoiceMode
    @State private var isApplyingDefaults = false
    @State private var microphonePermission: AVAudioApplication.recordPermission
    @AppStorage(VoiceScreenAwake.preferenceKey) private var keepScreenAwake = false
    @AppStorage(LiveVoiceOrbPower.preferenceKey) private var animateCallOrb = true
    @AppStorage(ReadAloudSpeed.preferenceKey) private var readAloudSpeedRaw = ReadAloudSpeed.normal.rawValue
    @AppStorage(ReadRepliesAloud.preferenceKey) private var readsRepliesAloud = false
    /// The Listens with or Speaks with page, open over this one.
    @State private var providerPage: VoiceProviderDescriptor.Kind?
    /// The OpenAI-compatible service's key as typed, for tts.openai.api_key.
    @State private var compatibleKeyDraft = ""
    /// The service's key was saved on this visit: a saved key is never
    /// kept in memory, so the page remembers that it's set.
    @State private var compatibleKeySaved = false
    /// The Service picked in the OpenAI-compatible card; nil follows the
    /// saved address.
    @State private var compatiblePresetChoice: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let spokenStopPhrases: [String]
    let spokenEndConversationPhrases: [String]
    let setStopPhrases: ([String]) -> Bool
    let setEndConversationPhrases: ([String]) -> Bool
    var geminiLive: GeminiLiveSettingsModel?
    var qwenLive: GeminiLiveSettingsModel?
    var gptLive: GPTLiveSettingsModel?
    var grokLive: GrokLiveSettingsModel?
    var localLive: LocalLiveSettingsModel?
    var liveStyle: LiveVoiceStyleSettingsModel?
    var voiceJobs: VoiceJobModelSettingsModel?
    var voiceReplies: VoiceReplyModelSettingsModel?
    var wake: WakePhraseSettingsModel?
    var lockedListening: VoiceLockedListeningSettingsModel?
    var pushToTalk: VoicePushToTalkSettingsModel?
    var turnPause: VoiceTurnPauseSettingsModel?
    var chatVoiceButton: ChatVoiceButtonSettingsModel?
    var speakerTalkOver: VoiceSpeakerTalkOverSettingsModel?
    var callSaves: VoiceCallSaveStatusModel?
    var agentSettingsChanged: (() -> Void)?
    /// The host's resolved profile name; nil falls back to the id.
    var profileName: String?
    /// Whether Conduit's connection to Hermes is up: the Hermes step reads
    /// Connected while the page asks Hermes again (issue 2712).
    var hermesConnected = false
    @State private var keepListeningWhenLocked: Bool
    @State private var pushToTalkEnabled: Bool
    @State private var turnPauseChoice: VoiceTurnPause
    /// The profile's own choice for the chat's big button; nil follows
    /// the app's.
    @State private var chatVoiceButtonOverride: ChatVoiceButtonAction?
    @State private var speakerTalkOverEnabled: Bool
    /// The phrase lists as last saved from this page. AppState doesn't
    /// publish a phrase save, so the page keeps its own copy for the
    /// editors and the reset button instead of waiting for a re-render.
    @State private var stopPhrasesShown: [String]
    @State private var endPhrasesShown: [String]
    @State private var stopPhrasesCustomized: Bool
    @State private var endPhrasesCustomized: Bool
    /// Bumped to reseed the phrase editors (a reset, a profile or language
    /// switch), never by the editors' own saves, so adding phrases keeps
    /// the keyboard up.
    @State private var phraseEditorsGeneration = 0

    init(
        service: HermesVoiceConfigurationService,
        profileName: String? = nil,
        hermesConnected: Bool = false,
        conversationController: VoiceConversationController,
        actions: VoiceSettingsActions = VoiceSettingsActions(),
        voiceEnabled: Bool = false,
        transcriptionMode: VoiceTranscriptionMode = .hermes,
        transcriptionModeChosen: Bool = false,
        speechOutput: VoiceSpeechOutput? = nil,
        appleSpeechAvailability: AppleSpeechRecognitionAvailability = .permissionRequired(localeIdentifier: Locale.current.identifier),
        continuousConversation: Bool = true,
        spokenStopPhrases: [String] = VoiceSpokenCommandDefaults.stopPhrases,
        spokenEndConversationPhrases: [String] = VoiceSpokenCommandDefaults.endConversationPhrases,
        setVoiceEnabled: @escaping (Bool) async -> Bool = { _ in false },
        setTranscriptionMode: @escaping (VoiceTranscriptionMode) async -> Bool = { _ in false },
        setSpeechOutput: @escaping (VoiceSpeechOutput) async -> Bool = { _ in false },
        setContinuousConversation: @escaping (Bool) async -> Bool = { _ in true },
        setStopPhrases: @escaping ([String]) -> Bool = { _ in true },
        setEndConversationPhrases: @escaping ([String]) -> Bool = { _ in true },
        geminiLive: GeminiLiveSettingsModel? = nil,
        qwenLive: GeminiLiveSettingsModel? = nil,
        gptLive: GPTLiveSettingsModel? = nil,
        grokLive: GrokLiveSettingsModel? = nil,
        localLive: LocalLiveSettingsModel? = nil,
        liveStyle: LiveVoiceStyleSettingsModel? = nil,
        voiceJobs: VoiceJobModelSettingsModel? = nil,
        voiceReplies: VoiceReplyModelSettingsModel? = nil,
        wake: WakePhraseSettingsModel? = nil,
        lockedListening: VoiceLockedListeningSettingsModel? = nil,
        pushToTalk: VoicePushToTalkSettingsModel? = nil,
        turnPause: VoiceTurnPauseSettingsModel? = nil,
        chatVoiceButton: ChatVoiceButtonSettingsModel? = nil,
        speakerTalkOver: VoiceSpeakerTalkOverSettingsModel? = nil,
        callSaves: VoiceCallSaveStatusModel? = nil,
        agentSettingsChanged: (() -> Void)? = nil
    ) {
        self.agentSettingsChanged = agentSettingsChanged
        self.geminiLive = geminiLive
        self.qwenLive = qwenLive
        self.gptLive = gptLive
        self.grokLive = grokLive
        self.localLive = localLive
        self.liveStyle = liveStyle
        self.voiceJobs = voiceJobs
        self.voiceReplies = voiceReplies
        self.wake = wake
        self.lockedListening = lockedListening
        self.pushToTalk = pushToTalk
        self.turnPause = turnPause
        self.chatVoiceButton = chatVoiceButton
        self.speakerTalkOver = speakerTalkOver
        self.callSaves = callSaves
        self.profileName = profileName
        self.hermesConnected = hermesConnected
        _keepListeningWhenLocked = State(initialValue: lockedListening?.enabled ?? false)
        _pushToTalkEnabled = State(initialValue: pushToTalk?.enabled ?? false)
        _turnPauseChoice = State(initialValue: turnPause?.choice ?? .standard)
        _chatVoiceButtonOverride = State(initialValue: chatVoiceButton?.choice)
        _speakerTalkOverEnabled = State(initialValue: speakerTalkOver?.enabled ?? false)
        self.service = service
        _conversationController = ObservedObject(wrappedValue: conversationController)
        self.actions = actions
        self.setVoiceEnabled = setVoiceEnabled
        self.setTranscriptionMode = setTranscriptionMode
        self.setSpeechOutput = setSpeechOutput
        self.setContinuousConversation = setContinuousConversation
        self.spokenStopPhrases = spokenStopPhrases
        self.spokenEndConversationPhrases = spokenEndConversationPhrases
        self.setStopPhrases = setStopPhrases
        self.setEndConversationPhrases = setEndConversationPhrases
        _stopPhrasesShown = State(initialValue: spokenStopPhrases)
        _endPhrasesShown = State(initialValue: spokenEndConversationPhrases)
        _stopPhrasesCustomized = State(initialValue: Self.isCustomStopList(spokenStopPhrases))
        _endPhrasesCustomized = State(initialValue: Self.isCustomEndList(spokenEndConversationPhrases))
        _voiceEnabled = State(initialValue: voiceEnabled)
        _transcriptionMode = State(initialValue: transcriptionMode)
        _transcriptionModeChosen = State(initialValue: transcriptionModeChosen)
        _speechOutputChoice = State(initialValue: speechOutput)
        self.savedSpeechOutput = speechOutput
        self.savedTranscriptionModeChosen = transcriptionModeChosen
        _microphonePermission = State(initialValue: AVAudioApplication.shared.recordPermission)
        _voiceMode = State(initialValue: qwenLive?.enabled == true ? .qwen : Self.mode(
            gemini: geminiLive?.enabled == true,
            gpt: gptLive?.enabled == true,
            grok: grokLive?.enabled == true,
            local: localLive?.enabled == true && localLive?.agent == true
        ))
        _appleSpeechAvailability = State(initialValue: appleSpeechAvailability)
        _continuousConversation = State(initialValue: continuousConversation)
    }

    var body: some View {
        ZStack {
            SettingsBackdrop()
            ScrollView {
                // Status first, then the mode and its own settings, then
                // what applies to every mode. Who listens and who speaks
                // each open a page of their own (Listens with, Speaks with).
                VStack(alignment: .leading, spacing: 24) {
                    SettingsPageScopeLine()
                    if let callSaves, callSaves.pendingCount > 0 {
                        VoiceCallSaveStatusSection(model: callSaves)
                    }
                    setupSection
                    voiceModeSection
                    liveModeSettings
                    readAloudSection
                    VoiceAudioDeviceSettingsSection()
                    callsSection
                    wakeSection
                    spokenControlsSection
                    if voiceMode == .classic, let voiceReplies {
                        VoiceReplyModelSettingsSection(settings: voiceReplies, pageIsChecking: service.isLoading)
                    }
                    if let voiceJobs {
                        VoiceJobModelSettingsSection(settings: voiceJobs)
                    }
                    if let chatVoiceButton {
                        chatVoiceButtonSection(chatVoiceButton)
                    }
                    if let agentSettingsChanged {
                        AgentSettingsModeSection(onChange: agentSettingsChanged)
                    }
                    DictationSettingsSection()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .modifier(V2SoftTopScrollEdge(isOn: true))
        }
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $providerPage) { kind in
            // Hermes' own settings, whose cards share titles with this page's.
            providerPageView(kind)
                .environment(\.settingsScopes, nil)
        }
        .task { await load() }
        // Back from a drop with a read Hermes didn't answer: ask again, so
        // the step doesn't keep saying to connect while connected.
        // One that comes back while a read is out has the service ask
        // again if that read fails, whichever read it is (issue 2729).
        .onChange(of: hermesConnected) { _, connected in
            service.noteHermesConnected(connected)
            guard connected, service.answered == false, !service.isLoading else { return }
            Task { await load() }
        }
        .onChange(of: service.snapshot.values) { _, newValues in
            // Preserve unsaved text while a provider field is being edited.
            for (key, value) in newValues where values[key] == nil { values[key] = value }
        }
        // A mode changed elsewhere (CarPlay, another profile's settings)
        // while this page stays open.
        .onChange(of: modelVoiceMode) { _, newValue in voiceMode = newValue }
        // A profile switch or an app language change re-renders the host
        // with other lists.
        .onChange(of: spokenStopPhrases) { _, phrases in
            guard phrases != stopPhrasesShown else { return }
            stopPhrasesShown = phrases
            stopPhrasesCustomized = Self.isCustomStopList(phrases)
            phraseEditorsGeneration += 1
        }
        .onChange(of: spokenEndConversationPhrases) { _, phrases in
            guard phrases != endPhrasesShown else { return }
            endPhrasesShown = phrases
            endPhrasesCustomized = Self.isCustomEndList(phrases)
            phraseEditorsGeneration += 1
        }
        .onChange(of: savedTranscriptionModeChosen) { _, chosen in
            if chosen { transcriptionModeChosen = true }
        }
        .onChange(of: savedSpeechOutput) { _, saved in
            speechOutputChoice = saved
        }
        // Back from iPhone Settings: the permission steps show what was allowed.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            microphonePermission = AVAudioApplication.shared.recordPermission
            appleSpeechAvailability = AppleOnDeviceSpeechTranscriber.currentAvailability()
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Set up voice

    private var setupSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Set up voice", table: .voice), symbol: "mic.badge.plus", tint: .conduitAccent) {
            Toggle("Enable voice on this device", isOn: Binding(
                get: { voiceEnabled },
                set: { setVoice($0) }
            ))
            .disabled(isApplyingDefaults)
            .accessibilityIdentifier("voice.enableToggle")
            Text(voiceEnabled
                 ? AppLocalization.string("Voice is on for \(profileDisplayName) on this iPhone.", table: .voice)
                 : AppLocalization.string("Turn this on to talk to \(profileDisplayName). Conduit asks for the microphone and Speech Recognition, and uses this iPhone to hear you and to speak the replies. Nothing to set up on Hermes.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if isApplyingDefaults {
                ProgressView(AppLocalization.string("Setting up voice…", table: .voice))
                    .scaledFont(.footnote)
            }
            if voiceEnabled {
                setupStatus
                // The tests run classic Voice's speech route; testButtons
                // assumes Classic. A test already running keeps its status.
                if voiceMode == .classic || isRunningTest { testButtons }
            }
            if let error = service.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .scaledFont(.footnote)
                    .foregroundStyle(.orange)
            }
        }
    }

    /// One line when everything is ready; otherwise only the steps that
    /// aren't, each with its fix.
    @ViewBuilder
    private var setupStatus: some View {
        let open = setupSteps.filter { $0.state != .done }
        VStack(alignment: .leading, spacing: 12) {
            if open.isEmpty {
                Label {
                    Text(AppLocalization.string("Ready to talk.", table: .voice))
                        .scaledFont(.subheadline.weight(.semibold))
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                }
                .accessibilityIdentifier("voice.ready")
            } else {
                ForEach(open) { step in setupStepRow(step) }
                Button {
                    Task { await load() }
                } label: {
                    Label(service.isLoading ? AppLocalization.string("Checking…") : AppLocalization.string("Check again"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.settings)
                .disabled(service.isLoading || isApplyingDefaults)
            }
        }
    }

    /// Hermes and the microphone; in Classic, who listens and who speaks
    /// too. A live mode brings its own listening and speaking.
    private var setupSteps: [SetupStep] {
        var steps = [hermesStep, microphoneStep]
        if voiceMode == .classic { steps += [speechToTextStep, assistantVoiceStep] }
        return steps
    }

    /// Connected once Hermes answered, and while the page asks again over
    /// a connection that's up, so opening the page or Check again never
    /// reads as reconnecting (issue 2712). A read Hermes didn't answer
    /// says what failed (issue 2711).
    private var hermesStep: SetupStep {
        if service.answered == true || (service.answered == nil && hermesConnected) {
            return setupStep(AppLocalization.string("Hermes"), detail: AppLocalization.string("Connected to \(profileDisplayName)", table: .voice), state: .done)
        }
        if service.isChecking {
            return setupStep(AppLocalization.string("Hermes"), detail: AppLocalization.string("Checking…"), state: .pending)
        }
        return setupStep(
            AppLocalization.string("Hermes"),
            detail: service.unansweredReason(hermesConnected: hermesConnected) ?? AppLocalization.string("Connect to Hermes before starting voice.", table: .voice),
            state: .attention
        )
    }

    private var microphoneStep: SetupStep {
        switch microphonePermission {
        case .granted:
            return setupStep(AppLocalization.string("Microphone", table: .voice), detail: AppLocalization.string("Allowed", table: .voice), state: .done)
        case .denied:
            return setupStep(
                AppLocalization.string("Microphone", table: .voice),
                detail: SystemSettings.worded(
                    iPhone: AppLocalization.string("Not allowed. Allow the microphone for Conduit in iPhone Settings.", table: .voice),
                    iPad: AppLocalization.string("Not allowed. Allow the microphone for Conduit in iPad Settings.", table: .voice),
                    mac: AppLocalization.string("Not allowed. Allow the microphone for Conduit in System Settings → Privacy & Security → Microphone.", table: .voice)
                ),
                state: .attention,
                fix: (label: AppLocalization.string("Open Settings"), action: { SystemSettings.open(.microphone) })
            )
        default:
            return setupStep(AppLocalization.string("Microphone", table: .voice), detail: AppLocalization.string("iOS asks the first time you talk.", table: .voice), state: .pending)
        }
    }

    private var speechToTextStep: SetupStep {
        let title = AppLocalization.string("Listens with", table: .voice)
        if transcriptionMode == .appleOnDevice {
            switch appleSpeechAvailability {
            case .ready:
                return setupStep(title, detail: AppLocalization.string("On this iPhone", table: .voice), state: .done)
            case .permissionRequired:
                return setupStep(
                    title,
                    detail: AppLocalization.string("On this iPhone. Speech Recognition isn't allowed yet.", table: .voice),
                    state: .pending,
                    fix: (label: AppLocalization.string("Allow"), action: { selectProvider(Self.appleProviderID, kind: .stt, force: true) })
                )
            case .permissionDenied:
                return setupStep(
                    title,
                    detail: SystemSettings.worded(
                        iPhone: AppLocalization.string("Speech Recognition isn't allowed. Allow it for Conduit in iPhone Settings, or pick another under Listens with.", table: .voice),
                        iPad: AppLocalization.string("Speech Recognition isn't allowed. Allow it for Conduit in iPad Settings, or pick another under Listens with.", table: .voice),
                        mac: AppLocalization.string("Speech Recognition isn't allowed. Allow it for Conduit in System Settings → Privacy & Security → Speech Recognition, or pick another under Listens with.", table: .voice)
                    ),
                    state: .attention,
                    fix: (label: AppLocalization.string("Open Settings"), action: { SystemSettings.open(.speechRecognition) })
                )
            case .unsupported:
                return setupStep(
                    title,
                    detail: AppLocalization.string("This iPhone can't transcribe your language on the device. Pick another under Listens with.", table: .voice),
                    state: .attention
                )
            }
        }
        if transcriptionMode == .speechServer {
            if let server = service.speechServer, server.available, let url = server.url {
                return setupStep(title, detail: url, state: .done)
            }
            if let server = service.speechServer, server.configured || server.pluginMissing {
                return setupStep(title, detail: server.reason ?? AppLocalization.string("Your speech server. Use Test connection under Listens with to check it.", table: .voice), state: .attention)
            }
            return setupStep(title, detail: AppLocalization.string("Your speech server. Use Test connection under Listens with to check it.", table: .voice), state: .pending)
        }
        if !service.snapshot.capability.isGatewayConnected {
            return setupStep(title, detail: AppLocalization.string("Not checked yet"), state: .pending)
        }
        let name = providerName(service.snapshot.selectedSTTProvider, kind: .stt)
        var useIPhone: (label: String, action: () -> Void)?
        if appleSpeechAvailability.canAttemptRecognition {
            useIPhone = (label: AppLocalization.string("Use this iPhone", table: .voice), action: { selectProvider(Self.appleProviderID, kind: .stt) })
        }
        if !service.snapshot.capability.supportsTranscription {
            return setupStep(
                title,
                detail: service.snapshot.capability.unavailableReason ?? AppLocalization.string("This Hermes profile has no ready speech-to-text provider.", table: .voice),
                state: .attention,
                fix: useIPhone
            )
        }
        switch VoiceSetupDefaults.providerReadiness(service.snapshot.selectedSTTProvider, in: service.snapshot.sttProviders) {
        case .ready:
            return setupStep(title, detail: AppLocalization.string("\(name) on Hermes", table: .voice), state: .done)
        case .notReady(let status):
            return setupStep(
                title,
                detail: AppLocalization.string("\(name) on Hermes isn't ready (\(VoiceProviderReadiness.label(forStatus: status))). This iPhone can do it instead, with nothing to install.", table: .voice),
                state: .attention,
                fix: useIPhone
            )
        case .unknown:
            return setupStep(title, detail: AppLocalization.string("\(name) on Hermes. Hermes doesn't report whether it's ready.", table: .voice), state: .pending, fix: useIPhone)
        }
    }

    private var assistantVoiceStep: SetupStep {
        let title = AppLocalization.string("Speaks with")
        if resolvedSpeechOutput == .onDevice {
            return setupStep(title, detail: AppLocalization.string("On this iPhone", table: .voice), state: .done)
        }
        if resolvedSpeechOutput == .speechServer {
            let waiting = AppLocalization.string("Your speech server. Give it the model address and key shown under Speaks with.", table: .voice)
            guard let voice = service.speechServerVoice else {
                return setupStep(title, detail: waiting, state: .pending)
            }
            if voice.drivesTurns, voice.available, !voice.pluginMissing {
                // Hermes answers on it: the server has nothing to be given.
                return setupStep(title, detail: AppLocalization.string("Your speech server", table: .voice), state: .done)
            }
            if voice.pluginMissing || !voice.available || voice.modelAddress == nil {
                return setupStep(title, detail: voice.reason ?? waiting, state: .attention)
            }
            if voice.answersAlone, voice.lastRequestAt == nil {
                // A server with a model of its own never asks for words:
                // the switch is what it needs, not the address and key.
                return setupStep(title, detail: AppLocalization.string("Your speech server answered a call by itself, so Hermes never got a turn. Turn on Hermes answers under Your speech server.", table: .voice), state: .attention)
            }
            return voice.lastRequestAt == nil
                ? setupStep(title, detail: waiting, state: .pending)
                : setupStep(title, detail: AppLocalization.string("Your speech server", table: .voice), state: .done)
        }
        let name = providerName(service.snapshot.selectedTTSProvider, kind: .tts)
        if service.snapshot.capability.supportsSpeech {
            return setupStep(title, detail: AppLocalization.string("\(name) on Hermes", table: .voice), state: .done)
        }
        if !service.snapshot.capability.isGatewayConnected {
            return setupStep(title, detail: AppLocalization.string("Not checked yet"), state: .pending)
        }
        return setupStep(
            title,
            detail: AppLocalization.string("\(name) isn't ready on Hermes. This iPhone can speak the replies instead, with nothing to set up.", table: .voice),
            state: .attention,
            fix: (label: AppLocalization.string("Use this iPhone", table: .voice), action: { selectProvider(Self.iPhoneVoiceProviderID, kind: .tts) })
        )
    }

    private var resolvedSpeechOutput: VoiceSpeechOutput {
        .resolved(chosen: speechOutputChoice, snapshot: service.snapshot.capability)
    }

    private enum SetupStepState {
        case done, attention, pending

        var color: Color {
            switch self {
            case .done: return .green
            case .attention: return .orange
            case .pending: return .secondary
            }
        }

        var accessibilityValue: String {
            switch self {
            case .done: return AppLocalization.string("Ready")
            case .attention: return AppLocalization.string("Needs attention")
            case .pending: return AppLocalization.string("Not checked yet")
            }
        }
    }

    private struct SetupStep: Identifiable {
        let title: String
        let detail: String
        let state: SetupStepState
        var fix: (label: String, action: () -> Void)?
        var id: String { title }
    }

    private func setupStep(
        _ title: String,
        detail: String,
        state: SetupStepState,
        fix: (label: String, action: () -> Void)? = nil
    ) -> SetupStep {
        SetupStep(title: title, detail: detail, state: state, fix: fix)
    }

    private func setupStepRow(_ step: SetupStep) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: step.state == .done ? "checkmark.circle.fill" : (step.state == .attention ? "exclamationmark.circle.fill" : "circle.dashed"))
                .foregroundStyle(step.state.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: step.title)
                    .scaledFont(.subheadline.weight(.semibold))
                Text(verbatim: step.detail)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(Text(verbatim: step.state.accessibilityValue))
            Spacer(minLength: 8)
            if let fix = step.fix {
                Button(fix.label, action: fix.action)
                    .buttonStyle(.settings)
                    .disabled(savingField != nil || isApplyingDefaults)
            }
        }
    }

    private var testButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            AdaptiveStack(spacing: 10) {
                Button { runTest(kind: .stt) } label: {
                    Label(AppLocalization.string("Test listening", table: .voice), systemImage: "mic")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 46)
                }
                .disabled(actions.runASRTest == nil || isRunningTest || !supportsSelectedTranscription)
                .conduitGlassControl(cornerRadius: 16, tint: .conduitAura.opacity(0.14))
                .accessibilityHint(AppLocalization.string("Records a short sample and shows what speech to text heard", table: .voice))

                Button { runTest(kind: .tts) } label: {
                    Label(AppLocalization.string("Test speaking", table: .voice), systemImage: "speaker.wave.2")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 46)
                }
                .disabled(actions.runTTSTest == nil || isRunningTest || !supportsSelectedSpeech)
                .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.14))
                .accessibilityHint(AppLocalization.string("Plays a short sample in the assistant's voice", table: .voice))
            }
            if let testStatus {
                Text(testStatus).scaledFont(.footnote).foregroundStyle(.secondary)
            } else if actions.runASRTest == nil || actions.runTTSTest == nil {
                Text("Live tests become available when the active voice session is connected.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            // The meter is visible only while the listening test is actually
            // recording (state .listening): once the sample is complete and
            // the state becomes .transcribing, capture input is no longer
            // the interesting signal, so the meter hides instead of
            // freezing at its last value. Never shown during TTS playback.
            if isRecordingASRTest, conversationController.state == .listening {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Microphone input")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                    VoiceMicrophoneLevelReader(meter: conversationController.microphoneMeter) { level in
                        VoiceInputLevelMeter(level: level, isActive: true)
                    }
                        .frame(height: 20)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text("Microphone input level"))
            }
        }
    }

    private func setVoice(_ requested: Bool) {
        let previous = voiceEnabled
        // Animated: turning voice on reveals the setup checklist and tests.
        let animation = ConduitMotion.ease(reduceMotion: reduceMotion)
        // Holds the switch from the tap on, so a second tap can't turn voice
        // off while the defaults are still being written.
        withAnimation(animation) {
            voiceEnabled = requested
            if requested { isApplyingDefaults = true }
        }
        Task {
            guard await setVoiceEnabled(requested) else {
                withAnimation(animation) {
                    voiceEnabled = previous
                    if requested { isApplyingDefaults = false }
                }
                return
            }
            if requested { await applySetupDefaults() }
        }
    }

    /// The one-switch happy path: fills in a speech-to-text choice and an
    /// assistant voice that work without anything installed on Hermes.
    /// A live mode brings its own speech, so the profile's Hermes speech
    /// config is left alone then; picking Classic shows the fixes instead.
    private func applySetupDefaults() async {
        isApplyingDefaults = true
        defer { isApplyingDefaults = false }
        guard voiceMode == .classic else { return }
        if service.answered != true { await load() }
        let plan = VoiceSetupDefaults.plan(
            transcriptionModeChosen: transcriptionModeChosen,
            appleSpeechAvailability: AppleOnDeviceSpeechTranscriber.currentAvailability(),
            snapshot: service.snapshot
        )
        if plan.usesOnDeviceTranscription {
            await applyProvider(Self.appleProviderID, kind: .stt)
        }
        await load()
    }

    // MARK: Voice mode

    private typealias VoiceMode = VoiceModeChoice

    /// The mode the profile's saved preferences say is on.
    private var modelVoiceMode: VoiceMode {
        // Local Live without agent mode is Classic's hands-free option.
        if qwenLive?.enabled == true { return .qwen }
        return Self.mode(gemini: geminiLive?.enabled == true, gpt: gptLive?.enabled == true, grok: grokLive?.enabled == true,
                  local: localLive?.enabled == true && localLive?.agent == true)
    }

    private static func mode(gemini: Bool, gpt: Bool, grok: Bool, local: Bool) -> VoiceMode {
        if gemini { return .gemini }
        if gpt { return .gpt }
        if grok { return .grok }
        if local { return .local }
        return .classic
    }

    private var availableVoiceModes: [VoiceMode] {
        VoiceMode.allCases.filter { mode in
            switch mode {
            case .classic: return true
            case .gemini: return geminiLive != nil
            case .qwen: return qwenLive != nil
            case .gpt: return gptLive != nil
            case .grok: return grokLive != nil
            case .local: return localLive != nil
            }
        }
    }

    @ViewBuilder
    private var voiceModeSection: some View {
        if availableVoiceModes.count > 1 {
            ConduitSettingsSection(title: AppLocalization.string("Voice mode"), symbol: "waveform", tint: .conduitAura) {
                ConduitMenuPicker(
                    value: voiceMode.rawValue,
                    choices: availableVoiceModes.map { (id: $0.rawValue, title: $0.title) },
                    onSelect: { selectVoiceMode($0) }
                ) {
                    Text("Mode").foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("voice.modePicker")
                Text(verbatim: voiceMode.summary)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The picked mode's own settings, shown right under the picker:
    /// Classic's listening and speaking, or a live mode's voice, key and
    /// call style.
    @ViewBuilder
    private var liveModeSettings: some View {
        switch voiceMode {
        case .classic:
            classicSection
        case .gemini:
            if let geminiLive {
                GeminiLiveSettingsSection(model: geminiLive, showsModeToggle: false)
                liveModeKey(Self.geminiKeys, note: AppLocalization.string("Gemini Live connects to Google with this key on your Hermes server.", table: .voice))
            }
        case .qwen:
            if let qwenLive {
                GeminiLiveSettingsSection(model: qwenLive, showsModeToggle: false)
                liveModeKey(["DASHSCOPE_API_KEY"], note: AppLocalization.string("The API key stays on your Hermes server, except a Bailian Token Plan key, which your iPhone or Watch may get for a call.", table: .voice))
            }
        case .gpt:
            if let gptLive {
                GPTLiveSettingsSection(model: gptLive, showsModeToggle: false)
                liveModeKey(Self.openAIVoiceKeys, note: AppLocalization.string("Only used for calls billed to the API key. Calls on your ChatGPT plan don't need it.", table: .voice))
            }
        case .grok:
            if let grokLive {
                GrokLiveSettingsSection(model: grokLive, showsModeToggle: false)
                liveModeKey(Self.xAIKeys, note: AppLocalization.string("Not needed when your Hermes server is signed in with SuperGrok.", table: .voice))
            }
        case .local:
            if let localLive {
                LocalLiveSettingsSection(service: service, agent: true, model: localLive)
            }
        }
        if voiceMode != .classic, let liveStyle {
            LiveVoiceStyleSettingsSection(model: liveStyle)
        }
    }

    /// Classic voice: who listens and who speaks, each on a page of its
    /// own, then how a conversation takes turns.
    private var classicSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Classic"), symbol: "waveform", tint: .conduitAura) {
            providerLinkRow(.stt) {
                SettingsLinkRow(title: AppLocalization.string("Listens with", table: .voice), value: providerChoiceTitle(.stt))
            }
            if keptOnHermes(.stt) { SettingsRowScopeLine("Listens with", in: "Classic") }
            providerLinkRow(.tts) {
                SettingsLinkRow(title: AppLocalization.string("Speaks with"), value: providerChoiceTitle(.tts))
            }
            if keptOnHermes(.tts) { SettingsRowScopeLine("Speaks with", in: "Classic") }
            if let pushToTalk {
                Toggle("Push to talk", isOn: Binding(
                    get: { pushToTalkEnabled },
                    set: { requested in
                        let previous = pushToTalkEnabled
                        pushToTalkEnabled = requested
                        if !pushToTalk.setEnabled(requested) {
                            pushToTalkEnabled = previous
                        }
                    }
                ))
                .onChange(of: pushToTalk.enabled) { _, newValue in pushToTalkEnabled = newValue }
                .accessibilityHint("In Classic voice, hold the microphone button to speak and let go to send.")
                Text("Classic voice: hold the microphone button while you speak and let go to send, so pauses never end your turn. Slide away before letting go to cancel. Pressing while Hermes speaks stops the reply. CarPlay, calls from Hermes and a locked phone stay hands-free.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            if let turnPause {
                ConduitMenuPicker(
                    value: turnPauseChoice,
                    choices: VoiceTurnPause.allCases.map { (id: $0, title: $0.title) },
                    onSelect: { requested in
                        Haptics.selection()
                        let previous = turnPauseChoice
                        turnPauseChoice = requested
                        if !turnPause.setChoice(requested) { turnPauseChoice = previous }
                    }
                ) {
                    Text(AppLocalization.string("Pause before sending", table: .voice)).foregroundStyle(.secondary)
                }
                .onChange(of: turnPause.choice) { _, newValue in turnPauseChoice = newValue }
                Text(AppLocalization.string("How long you can pause to think before Conduit sends what you said: about 1 second, 3.5 or 5. It counts wherever you talk hands-free: CarPlay, calls from Hermes and a locked phone too.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Toggle("Continuous Conversation", isOn: Binding(
                get: { continuousConversation },
                set: { requested in
                    let previous = continuousConversation
                    continuousConversation = requested
                    Task {
                        if !(await setContinuousConversation(requested)) {
                            continuousConversation = previous
                        }
                    }
                }
            ))
            .accessibilityHint("Automatically listens again after each response and keeps listening through silence. Turn off to start each listening turn manually.")
            // With push to talk every turn starts on a press.
            .disabled(pushToTalk != nil && pushToTalkEnabled)
            Text(pushToTalk != nil && pushToTalkEnabled
                ? AppLocalization.string("Not used while push to talk is on: each turn starts when you hold the button.", table: .voice)
                : AppLocalization.string("When enabled, Conduit automatically listens again after each response and keeps listening through long silences until you pause the mic. When disabled, the session stays open and you start the next listening turn manually. This does not change Pause Mic, Interrupt, Close, or wake-word settings.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if let lockedListening {
                Toggle("Keep listening when locked", isOn: Binding(
                    get: { keepListeningWhenLocked },
                    set: { requested in
                        let previous = keepListeningWhenLocked
                        keepListeningWhenLocked = requested
                        if !lockedListening.setEnabled(requested) {
                            keepListeningWhenLocked = previous
                        }
                    }
                ))
                .onChange(of: lockedListening.enabled) { _, newValue in keepListeningWhenLocked = newValue }
                Text("A voice conversation that is already listening keeps going when you lock the phone or switch apps, so you can talk hands-free. While locked, Conduit always listens again after each response and keeps listening through silence. End it by saying a goodbye phrase or from the app. Uses more battery.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// A row that opens Listens with or Speaks with, naming what's in use.
    private func providerLinkRow(_ kind: VoiceProviderDescriptor.Kind, label: () -> SettingsLinkRow) -> some View {
        Button {
            providerPage = kind
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(kind == .stt ? "voice.listensWith" : "voice.speaksWith")
    }

    private func providerPageTitle(_ kind: VoiceProviderDescriptor.Kind) -> String {
        kind == .stt ? AppLocalization.string("Listens with", table: .voice) : AppLocalization.string("Speaks with")
    }

    /// What Listens with or Speaks with is set to, in a word or two.
    private func providerChoiceTitle(_ kind: VoiceProviderDescriptor.Kind) -> String {
        switch selectedProviderChoice(kind) {
        case Self.appleProviderID, Self.iPhoneVoiceProviderID:
            return AppLocalization.string("On this iPhone", table: .voice)
        case Self.speechServerProviderID, Self.speechServerVoiceProviderID:
            return AppLocalization.string("Your speech server", table: .voice)
        case Self.compatibleProviderID:
            return compatiblePreset(forAddress: savedBaseURL)?.name
                ?? AppLocalization.string("OpenAI-compatible service", table: .voice)
        case let id:
            return providerName(id, kind: kind)
        }
    }

    /// Whether what's picked is in Hermes' config; the iPhone's own speech
    /// and a speech server are picked in Conduit's voice preferences.
    private func keptOnHermes(_ kind: VoiceProviderDescriptor.Kind) -> Bool {
        let picked = selectedProviderChoice(kind)
        return ![Self.appleProviderID, Self.iPhoneVoiceProviderID, Self.speechServerProviderID, Self.speechServerVoiceProviderID].contains(picked)
    }

    // MARK: Listens with, Speaks with

    /// The page Listens with or Speaks with opens: every choice, grouped by
    /// where it runs, then the chosen one's setup.
    private func providerPageView(_ kind: VoiceProviderDescriptor.Kind) -> some View {
        ZStack {
            SettingsBackdrop()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text(kind == .stt
                         ? AppLocalization.string("How Classic voice hears what you say.", table: .voice)
                         : AppLocalization.string("The voice Classic speaks with and Read Aloud reads with. Live modes use their own.", table: .voice))
                        .settingsCaption()
                    providerChoicesSection(kind)
                    providerSetupSection(kind)
                    if kind == .stt { localHandsFreeSection }
                    if let error = service.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .scaledFont(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .navigationTitle(providerPageTitle(kind))
        .navigationBarTitleDisplayMode(.inline)
        .readableSettingsColumn()
        .v2TabBarClearance()
    }

    private struct ProviderChoice: Identifiable {
        let id: String
        let title: String
        var detail: String?
    }

    /// Choices grouped as On this iPhone, On Hermes and Your own service.
    private func providerChoiceGroups(_ kind: VoiceProviderDescriptor.Kind) -> [(title: String, choices: [ProviderChoice])] {
        let providers = kind == .stt ? service.snapshot.sttProviders : service.snapshot.ttsProviders
        let hermes = providers.map { ProviderChoice(id: $0.descriptor.id, title: $0.descriptor.displayName) }
        let device: [ProviderChoice]
        let own: [ProviderChoice]
        if kind == .stt {
            device = [ProviderChoice(id: Self.appleProviderID, title: AppLocalization.string("On this iPhone", table: .voice),
                                     detail: AppLocalization.string("Apple's speech recognition, on the device. Free.", table: .voice))]
            own = [ProviderChoice(id: Self.speechServerProviderID, title: AppLocalization.string("Your speech server", table: .voice),
                                  detail: AppLocalization.string("Understands what you say. For example, the speech-to-speech server Hermes Live Voice runs.", table: .voice))]
        } else {
            device = [ProviderChoice(id: Self.iPhoneVoiceProviderID, title: AppLocalization.string("On this iPhone", table: .voice),
                                     detail: AppLocalization.string("The voices built into iOS. Free.", table: .voice))]
            var services: [ProviderChoice] = []
            if providers.contains(where: { $0.descriptor.id == Self.openAITTSProviderID }) {
                services.append(ProviderChoice(id: Self.compatibleProviderID, title: AppLocalization.string("OpenAI-compatible service", table: .voice),
                                               detail: AppLocalization.string("fish.audio, Chatterbox, Kokoro and other servers that speak OpenAI's speech API.", table: .voice)))
            }
            services.append(ProviderChoice(id: Self.speechServerVoiceProviderID, title: AppLocalization.string("Your speech server", table: .voice),
                                           detail: AppLocalization.string("Replies in your speech server's own voice, so one server listens and speaks. Needs plugin 0.42 or later.", table: .voice)))
            own = services
        }
        var groups: [(title: String, choices: [ProviderChoice])] = [(AppLocalization.string("On this iPhone", table: .voice), device)]
        if !hermes.isEmpty { groups.append((AppLocalization.string("On Hermes", table: .voice), hermes)) }
        groups.append((AppLocalization.string("Your own service", table: .voice), own))
        return groups
    }

    private func providerChoicesSection(_ kind: VoiceProviderDescriptor.Kind) -> some View {
        let selected = selectedProviderChoice(kind)
        let groups = providerChoiceGroups(kind)
        // Picks wait for Hermes' own answer (#1533), and one at a time.
        let disabled = service.answered != true || service.isLoading || savingField != nil
        return ConduitSettingsSection(title: providerPageTitle(kind), symbol: kind == .stt ? "waveform" : "speaker.wave.3", tint: kind == .stt ? .conduitAura : .conduitAccent) {
            ForEach(groups, id: \.title) { group in
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: group.title)
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(group.choices) { choice in
                        Button {
                            chooseProvider(choice.id, kind: kind)
                        } label: {
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: choice.title)
                                        .scaledFont(.subheadline)
                                        .foregroundStyle(.primary)
                                    if let detail = choice.detail {
                                        Text(verbatim: detail)
                                            .scaledFont(.caption)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer(minLength: 8)
                                if choice.id == selected {
                                    Image(systemName: "checkmark")
                                        .scaledFont(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.conduitAccent)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(disabled)
                        .accessibilityAddTraits(choice.id == selected ? .isSelected : [])
                        .accessibilityIdentifier("voice.\(kind.rawValue).choice.\(choice.id)")
                    }
                }
            }
            if service.answered != true, service.isChecking {
                ProgressView(AppLocalization.string("Loading profile voice settings…"))
                    .scaledFont(.footnote)
            }
        }
    }

    /// The chosen provider's own settings: its model, voice, key, address.
    @ViewBuilder
    private func providerSetupSection(_ kind: VoiceProviderDescriptor.Kind) -> some View {
        let choice = selectedProviderChoice(kind)
        if kind == .tts, choice == Self.compatibleProviderID || voiceServerDraft != nil {
            compatibleServiceSection
        } else {
            let providers = kind == .stt ? service.snapshot.sttProviders : service.snapshot.ttsProviders
            ConduitSettingsSection(title: providerChoiceTitle(kind), symbol: "slider.horizontal.3", tint: kind == .stt ? .conduitAura : .conduitAccent) {
                if kind == .stt, transcriptionMode == .appleOnDevice {
                    appleOnDeviceDetail
                } else if kind == .tts, resolvedSpeechOutput == .onDevice {
                    iPhoneVoiceDetail
                } else if kind == .tts, resolvedSpeechOutput == .speechServer {
                    SpeechServerVoiceSettingsView(service: service)
                } else if kind == .stt, transcriptionMode == .speechServer {
                    SpeechServerSettingsView(service: service)
                } else if let selected = providers.first(where: { $0.descriptor.id == selectedProvider(kind) }) {
                    providerDetail(selected)
                } else if service.snapshot.capability.isGatewayConnected {
                    Text(kind == .stt
                         ? AppLocalization.string("No transcription providers were discovered for this Hermes profile.", table: .voice)
                         : AppLocalization.string("No speech providers were discovered for this Hermes profile.", table: .voice))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
                if kind == .stt, transcriptionMode == .hermes {
                    liveTranscriptionToggle
                }
            }
        }
    }

    /// Classic's hands-free call on the user's own speech server: one
    /// Hermes turn per utterance, the way Local Live first worked.
    @ViewBuilder
    private var localHandsFreeSection: some View {
        if let localLive {
            let on = localLive.enabled && !localLive.agent
            ConduitSettingsSection(title: AppLocalization.string("Hands-free calls", table: .voice), symbol: "phone.and.waveform", tint: .conduitAura) {
                Toggle(AppLocalization.string("Hands-free on your speech server", table: .voice), isOn: Binding(
                    get: { on },
                    set: { wanted in
                        // Animated: on reveals the speech server's section.
                        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
                            if wanted { localLive.setAgent(false) }
                            localLive.setEnabled(wanted)
                        }
                    }
                ))
                .accessibilityIdentifier("voice.localHandsFree")
                Text(AppLocalization.string("Voice opens a call through your own speech server instead, and every utterance goes to Hermes as a turn in the call's chat. For quicker replies, pick Local under Voice mode.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if on {
                LocalLiveSettingsSection(service: service, agent: false)
            }
        }
    }

    private func chooseProvider(_ id: String, kind: VoiceProviderDescriptor.Kind) {
        guard savingField == nil, id != selectedProviderChoice(kind) else { return }
        withAnimation(.snappy) { voiceServerDraft = nil }
        if kind == .tts, id == Self.compatibleProviderID {
            useCompatibleService()
        } else if kind == .tts, id == Self.openAITTSProviderID, Self.isOwnVoiceServer(savedBaseURL) {
            useOpenAIsOwnServer()
        } else {
            selectProvider(id, kind: kind)
        }
    }

    // MARK: OpenAI-compatible service

    static let openAITTSProviderID = "openai"
    /// Speaks with's OpenAI-compatible service: Hermes' OpenAI speech
    /// pointed at another server (tts.openai.base_url). Not a provider of
    /// Hermes' own.
    static let compatibleProviderID = "conduit_openai_compatible"

    /// A service the OpenAI-compatible card can fill in: its address and
    /// the rate it streams speech at, when that isn't OpenAI's 24 kHz.
    struct CompatibleVoicePreset: Equatable {
        let id: String
        let name: String
        let host: String
        let address: String
        let sampleRate: String?
    }

    /// fish.audio streams `pcm` at 44.1 kHz and doesn't say so in the
    /// response, so Hermes, which assumes OpenAI's 24 kHz, has to be told.
    static let compatiblePresets = [
        CompatibleVoicePreset(id: "fish", name: "fish.audio", host: "api.fish.audio", address: "https://api.fish.audio/compat/v1", sampleRate: "44100")
    ]

    static let otherPresetID = "other"

    /// The preset whose host the address names.
    static func compatiblePreset(forAddress address: String) -> CompatibleVoicePreset? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let host = URL(string: withScheme)?.host?.lowercased() else { return nil }
        return compatiblePresets.first { host == $0.host }
    }

    private func compatiblePreset(forAddress address: String) -> CompatibleVoicePreset? {
        Self.compatiblePreset(forAddress: address)
    }

    /// The OpenAI section's saved address, as Hermes last said.
    private var savedBaseURL: String {
        service.snapshot.values["tts.openai.base_url"] ?? ""
    }

    /// A Base URL that isn't empty and isn't OpenAI's own API.
    static func isOwnVoiceServer(_ baseURL: String) -> Bool {
        VoiceConfigurationParser.isOwnVoiceServer(baseURL)
    }

    /// An address naming OpenAI's own API.
    static func isOpenAIsOwnServer(_ baseURL: String) -> Bool {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        let host = URL(string: withScheme)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? ""
        return host == "api.openai.com"
    }

    /// OpenAI speech is only picked once a service's address is saved, so
    /// no reply is ever sent to OpenAI's cloud on the way to setting it up.
    /// Without one, the card asks for the address first.
    private func useCompatibleService() {
        if Self.isOwnVoiceServer(savedBaseURL) {
            selectProvider(Self.openAITTSProviderID, kind: .tts)
        } else {
            withAnimation(.snappy) { voiceServerDraft = "" }
        }
    }

    /// What the service set: its key, rate, voice ID, model and address.
    static let compatibleServiceKeys = ["tts.openai.api_key", "tts.openai.pcm_sample_rate", "tts.openai.voice", "tts.openai.model", "tts.openai.base_url"]

    /// Takes the service's settings out, so OpenAI speech is
    /// OpenAI's own again: its API, its 24 kHz and the profile's OpenAI key.
    private func leaveCompatibleService() async -> Bool {
        // One request takes them all out, so a failure never leaves the
        // address without its key (Hermes would send the OpenAI key there).
        guard await service.clear(keys: Self.compatibleServiceKeys) else { return false }
        for key in Self.compatibleServiceKeys { values[key] = nil }
        compatibleKeySaved = false
        return true
    }

    /// OpenAI itself, after a service had its address: the service's
    /// settings come out first, so replies go to OpenAI's own API.
    private func useOpenAIsOwnServer() {
        savingField = "tts.provider"
        Task { @MainActor in
            let left = await leaveCompatibleService()
            savingField = nil
            if left { selectProvider(Self.openAITTSProviderID, kind: .tts) }
        }
    }

    private var compatibleServiceSection: some View {
        let inUse = selectedProviderChoice(.tts) == Self.compatibleProviderID
        // The address decides, unless Other was picked to type one.
        let presetID = compatiblePresetChoice == Self.otherPresetID
            ? Self.otherPresetID
            : compatiblePreset(forAddress: inUse ? (values["tts.openai.base_url"] ?? savedBaseURL) : (voiceServerDraft ?? ""))?.id ?? Self.otherPresetID
        let preset = Self.compatiblePresets.first { $0.id == presetID }
        return ConduitSettingsSection(title: AppLocalization.string("OpenAI-compatible service", table: .voice), symbol: "server.rack", tint: .conduitAccent) {
            ConduitMenuPicker(
                value: presetID,
                choices: Self.compatiblePresets.map { (id: $0.id, title: $0.name) }
                    + [(id: Self.otherPresetID, title: AppLocalization.string("Other"))],
                onSelect: { pickCompatiblePreset($0, inUse: inUse) }
            ) {
                Text(AppLocalization.string("Service", table: .voice)).foregroundStyle(.secondary)
            }
            .disabled(savingField != nil)
            .accessibilityIdentifier("voice.compatible.service")
            if inUse {
                compatibleServiceFields(preset: preset)
            } else {
                compatibleAddressField
            }
        }
    }

    private func pickCompatiblePreset(_ id: String, inUse: Bool) {
        compatiblePresetChoice = id
        guard let preset = Self.compatiblePresets.first(where: { $0.id == id }) else { return }
        if inUse {
            Task { @MainActor in await applyCompatiblePreset(preset) }
        } else {
            voiceServerDraft = preset.address
            voiceServerSaveError = nil
        }
    }

    /// Saves a preset's address and sample rate over the saved ones.
    private func applyCompatiblePreset(_ preset: CompatibleVoicePreset) async {
        savingField = "tts.openai.base_url"
        defer { savingField = nil }
        guard await service.save(value: preset.address, for: "tts.openai.base_url") else { return }
        values["tts.openai.base_url"] = service.snapshot.values["tts.openai.base_url"]
        if let rate = preset.sampleRate {
            _ = await service.save(value: rate, for: "tts.openai.pcm_sample_rate")
            values["tts.openai.pcm_sample_rate"] = service.snapshot.values["tts.openai.pcm_sample_rate"]
        }
    }

    /// Before OpenAI speech is picked: the service's address, saved first.
    private var compatibleAddressField: some View {
        let draft = (voiceServerDraft ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            TextField(AppLocalization.string("Address"), text: Binding(
                get: { voiceServerDraft ?? "" },
                set: {
                    voiceServerDraft = $0
                    voiceServerSaveError = nil
                }
            ), prompt: Text(verbatim: "https://api.fish.audio/compat/v1"))
                .textContentType(.URL)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.done)
                .onSubmit { saveVoiceServerAddress() }
                .accessibilityIdentifier("voice.compatible.address")
            if !draft.isEmpty, !Self.isOwnVoiceServer(draft) {
                Text(AppLocalization.string("For OpenAI itself, pick OpenAI under On Hermes.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.orange)
            } else if let voiceServerSaveError {
                Text(verbatim: voiceServerSaveError)
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(AppLocalization.string("Where the service answers, usually ending in /v1.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            // The key comes with the address: without one of its own, Hermes
            // would send the profile's OpenAI key to the service.
            SecureField(AppLocalization.string("Paste the service's key", table: .voice), text: $compatibleKeyDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .submitLabel(.done)
                .onSubmit { saveVoiceServerAddress() }
                .accessibilityIdentifier("voice.compatible.setupKey")
            Text(AppLocalization.string("Used only for this service. Going back to OpenAI takes it out.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button(AppLocalization.string("Cancel"), role: .cancel) {
                    compatibleKeyDraft = ""
                    voiceServerSaveError = nil
                    compatiblePresetChoice = nil
                    withAnimation(.snappy) { voiceServerDraft = nil }
                }
                .disabled(savingField != nil)
                Spacer()
                Button { saveVoiceServerAddress() } label: {
                    if savingField == "tts.openai.base_url" { ProgressView() } else { Text(AppLocalization.string("Save and use", table: .voice)) }
                }
                .accessibilityLabel(Text(AppLocalization.string("Save and use", table: .voice)))
                .buttonStyle(.borderedProminent)
                .disabled(savingField != nil || !Self.isOwnVoiceServer(draft) || compatibleKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("voice.compatible.save")
            }
        }
    }

    /// Saves the service's key, then its address (and a known service's
    /// sample rate), then picks OpenAI speech so its voice can be set. The
    /// key goes first so the address never stands without it: Hermes reads
    /// it before the OpenAI env keys, which would otherwise go to the
    /// service. A failed save keeps the fields, with Hermes' error under them.
    private func saveVoiceServerAddress() {
        let address = (voiceServerDraft ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let typedKey = compatibleKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard savingField == nil, Self.isOwnVoiceServer(address), !typedKey.isEmpty else { return }
        let key = "tts.openai.base_url"
        savingField = key
        Task { @MainActor in
            voiceServerSaveError = nil
            let apiKey = "tts.openai.api_key"
            guard await service.save(value: typedKey, for: apiKey) else {
                savingField = nil
                voiceServerSaveError = service.errorMessage ?? AppLocalization.string("Could not save \(apiKey).")
                return
            }
            let saved = await service.save(value: address, for: key)
            values[key] = service.snapshot.values[key]
            guard saved, Self.isOwnVoiceServer(service.snapshot.values[key] ?? "") else {
                savingField = nil
                voiceServerSaveError = service.errorMessage ?? AppLocalization.string("Could not save \(key).")
                // The key alone would go to OpenAI's own API, so it comes out.
                _ = await service.clear(keys: [apiKey])
                return
            }
            if let rate = compatiblePreset(forAddress: address)?.sampleRate {
                let rateKey = "tts.openai.pcm_sample_rate"
                let rateSaved = await service.save(value: rate, for: rateKey)
                values[rateKey] = service.snapshot.values[rateKey]
                // Without its rate the service would play too fast or too
                // slow, so OpenAI speech isn't picked; Save tries again.
                guard rateSaved else {
                    savingField = nil
                    voiceServerSaveError = service.errorMessage ?? AppLocalization.string("Could not save \(rateKey).")
                    return
                }
            }
            savingField = nil
            voiceServerDraft = nil
            compatibleKeyDraft = ""
            compatibleKeySaved = true
            selectProvider(Self.openAITTSProviderID, kind: .tts)
        }
    }

    /// The fields Hermes reads for the service, in tts.openai.
    static let compatibleFields = [
        VoiceTypedField(key: "tts.openai.base_url", label: AppLocalization.string("Address"), help: AppLocalization.string("Where the service answers, usually ending in /v1.", table: .voice), kind: .text, defaultValue: ""),
        VoiceTypedField(key: "tts.openai.voice", label: AppLocalization.string("Voice ID", table: .voice), help: AppLocalization.string("The service's ID for the voice to speak with. Without one, Hermes asks for OpenAI's alloy.", table: .voice), kind: .text, defaultValue: ""),
        VoiceTypedField(key: "tts.openai.model", label: AppLocalization.string("Model"), help: AppLocalization.string("Leave blank for the service's default.", table: .voice), kind: .text, defaultValue: "")
    ]

    /// Sample rates a service may stream at; blank leaves it to Hermes
    /// (24 kHz, or what the service says).
    static let compatibleSampleRates = ["", "16000", "22050", "24000", "44100", "48000"]

    static func sampleRateTitle(_ rate: String) -> String {
        guard let hertz = Double(rate) else { return AppLocalization.string("Automatic") }
        let kilohertz = hertz / 1000
        let number = kilohertz.rounded() == kilohertz ? String(Int(kilohertz)) : String(kilohertz)
        return "\(number) kHz"
    }

    @ViewBuilder
    private func compatibleServiceFields(preset: CompatibleVoicePreset?) -> some View {
        ForEach(Self.compatibleFields) { field in
            VoiceProviderFieldEditor(
                field: field,
                value: Binding(
                    get: { values[field.key] ?? service.snapshot.values[field.key] ?? field.defaultValue },
                    set: { values[field.key] = $0 }
                ),
                isSaving: savingField == field.key,
                ready: service.answered == true,
                save: { value in
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if field.key == "tts.openai.base_url", !trimmed.isEmpty, !Self.isOwnVoiceServer(trimmed), !Self.isOpenAIsOwnServer(trimmed) {
                        // Not an address at all: the saved one stays, rather than the service leaving.
                        values[field.key] = service.snapshot.values[field.key] ?? ""
                    } else if field.key == "tts.openai.base_url", !Self.isOwnVoiceServer(trimmed) {
                        // A cleared address, or OpenAI's own, leaves the service
                        // and takes what it set with it.
                        savingField = field.key
                        let left = await leaveCompatibleService()
                        savingField = nil
                        // A failed leave shows the saved address again.
                        if !left { values[field.key] = service.snapshot.values[field.key] ?? "" }
                    } else {
                        // A preset's address brings its rate; another service's
                        // address takes a preset's rate out, keeping a rate picked by hand.
                        let oldPreset = compatiblePreset(forAddress: savedBaseURL)
                        await save(value: value, field: field)
                        let rateKey = "tts.openai.pcm_sample_rate"
                        let savedRate = service.snapshot.values[rateKey] ?? ""
                        let newPreset = compatiblePreset(forAddress: service.snapshot.values[field.key] ?? "")
                        // Only when the saved address moved onto or off a
                        // preset, and the rate is still automatic or the old preset's.
                        let rateIsntHandPicked = savedRate.isEmpty || savedRate == oldPreset?.sampleRate
                        let newRate = newPreset?.id == oldPreset?.id || !rateIsntHandPicked ? nil : (newPreset?.sampleRate ?? "")
                        if field.key == "tts.openai.base_url", let newRate, newRate != savedRate {
                            savingField = rateKey
                            _ = await service.save(value: newRate, for: rateKey)
                            values[rateKey] = service.snapshot.values[rateKey] ?? ""
                            savingField = nil
                        }
                    }
                }
            )
        }
        compatibleKeyRow
        VStack(alignment: .leading, spacing: 4) {
            let rate = values["tts.openai.pcm_sample_rate"] ?? service.snapshot.values["tts.openai.pcm_sample_rate"] ?? ""
            ConduitMenuPicker(
                value: rate,
                // A rate saved outside the list shows as itself.
                choices: (Self.compatibleSampleRates.contains(rate) ? Self.compatibleSampleRates : Self.compatibleSampleRates + [rate])
                    .map { (id: $0, title: Self.sampleRateTitle($0)) },
                onSelect: { picked in
                    guard picked != rate else { return }
                    values["tts.openai.pcm_sample_rate"] = picked
                    Task { @MainActor in
                        savingField = "tts.openai.pcm_sample_rate"
                        _ = await service.save(value: picked, for: "tts.openai.pcm_sample_rate")
                        values["tts.openai.pcm_sample_rate"] = service.snapshot.values["tts.openai.pcm_sample_rate"] ?? ""
                        savingField = nil
                    }
                }
            ) {
                Text(AppLocalization.string("Sample rate", table: .voice)).foregroundStyle(.secondary)
            }
            .disabled(service.answered != true || savingField != nil)
            .accessibilityIdentifier("voice.compatible.sampleRate")
            Text(AppLocalization.string("The rate the service streams speech at. If replies sound slow and deep, or fast and high, it doesn't match.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
        if preset?.id == "fish" {
            Text(AppLocalization.string("Your voice's ID is on its page on fish.audio. Your key is under API Keys there.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// The service's own key, kept in tts.openai.api_key on the Hermes
    /// host, so the profile's OpenAI key stays OpenAI's.
    private var compatibleKeyRow: some View {
        let isSet = compatibleKeySaved || !(service.snapshot.values["tts.openai.api_key"] ?? "").isEmpty
        let key = "tts.openai.api_key"
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(AppLocalization.string("API key"))
                Spacer(minLength: 8)
                Text(isSet ? AppLocalization.string("Set") : AppLocalization.string("Not set"))
                    .foregroundStyle(isSet ? Color.green : Color.secondary)
            }
            .scaledFont(.subheadline)
            SecureField(isSet ? AppLocalization.string("Replace key", table: .voice) : AppLocalization.string("Paste the service's key", table: .voice), text: $compatibleKeyDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("voice.compatible.key")
            HStack {
                Text(AppLocalization.string("Used only for this service. Going back to OpenAI takes it out.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button(savingField == key ? AppLocalization.string("Saving…") : AppLocalization.string("Save")) {
                    let typed = compatibleKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { @MainActor in
                        savingField = key
                        if await service.save(value: typed, for: key) {
                            compatibleKeySaved = true
                            compatibleKeyDraft = ""
                        }
                        savingField = nil
                    }
                }
                .scaledFont(.caption.weight(.semibold))
                .disabled(service.answered != true || savingField != nil || compatibleKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    /// Keys each live mode reads on the Hermes host, in the host's order.
    static let geminiKeys = ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
    static let openAIVoiceKeys = ["VOICE_TOOLS_OPENAI_KEY", "OPENAI_API_KEY"]
    static let xAIKeys = ["XAI_API_KEY"]

    /// The live mode's key, right under its settings. Hidden when this
    /// Hermes can't take voice settings at all, since saving would fail.
    @ViewBuilder
    private func liveModeKey(_ keys: [String], note: String) -> some View {
        if service.isLoading || service.snapshot.capability.isGatewayConnected {
            VoiceAPIKeySection(service: service, keys: keys, note: note)
        }
    }

    private var supportsSelectedSpeech: Bool {
        resolvedSpeechOutput != .hermes || service.snapshot.capability.supportsSpeech
    }

    private func selectVoiceMode(_ id: String) {
        guard let mode = VoiceMode(rawValue: id), mode != voiceMode else { return }
        voiceMode = mode
        // Turning one live mode on turns the others off (AppState keeps one
        // live engine per profile); Classic is every live mode off.
        switch mode {
        case .classic:
            qwenLive?.setEnabled(false)
            geminiLive?.setEnabled(false)
            gptLive?.setEnabled(false)
            grokLive?.setEnabled(false)
            localLive?.setEnabled(false)
        case .gemini: geminiLive?.setEnabled(true)
        case .qwen: qwenLive?.setEnabled(true)
        case .gpt: gptLive?.setEnabled(true)
        case .grok: grokLive?.setEnabled(true)
        case .local:
            localLive?.setAgent(true)
            localLive?.setEnabled(true)
        }
    }

    // MARK: Conversation

    /// The mic in this profile's chats, or the app's choice.
    private func chatVoiceButtonSection(_ model: ChatVoiceButtonSettingsModel) -> some View {
        ConduitSettingsSection(title: AppLocalization.string("Chat voice button"), symbol: "mic.circle", tint: .conduitAccent) {
            Text("What the mic in this profile's chats does, with the keyboard up or down. App setting follows Settings > Appearance.")
                .settingsCaption()
            ConduitMenuPicker(
                value: chatVoiceButtonOverride,
                choices: Self.chatVoiceButtonChoices(appChoice: model.appChoice),
                onSelect: { requested in
                    Haptics.selection()
                    let previous = chatVoiceButtonOverride
                    chatVoiceButtonOverride = requested
                    if !model.setChoice(requested) {
                        chatVoiceButtonOverride = previous
                    }
                }
            ) {
                Text("Tap").foregroundStyle(.secondary)
            }
            .onChange(of: model.choice) { _, newValue in chatVoiceButtonOverride = newValue }
        }
    }

    /// The app's choice first, named, then each thing the mic can do.
    static func chatVoiceButtonChoices(appChoice: ChatVoiceButtonAction) -> [(id: ChatVoiceButtonAction?, title: String)] {
        let appSetting: (id: ChatVoiceButtonAction?, title: String) = (
            id: nil,
            title: AppLocalization.string("App setting (\(appChoice.title))", table: .voice)
        )
        return [appSetting] + ChatVoiceButtonAction.offered.map { (id: Optional($0), title: $0.title) }
    }

    /// How a voice conversation behaves on the call screen, in every mode.
    private var callsSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Calls", table: .voice), symbol: "phone.connection", tint: .conduitAccent) {
            if let speakerTalkOver {
                Toggle("Talk over Hermes on the speaker", isOn: Binding(
                    get: { speakerTalkOverEnabled },
                    set: { requested in
                        speakerTalkOverEnabled = requested
                        speakerTalkOver.setEnabled(requested)
                    }
                ))
                .onChange(of: speakerTalkOver.enabled) { _, newValue in speakerTalkOverEnabled = newValue }
                Text(AppLocalization.string("Experimental. Keeps the microphone open while Hermes reads its reply on the phone's speaker or in the car, with iOS echo cancellation, so you can speak over it to start a new turn. Headphones and AirPods always allow this. Turn it off if Hermes keeps cutting itself off. Works with every Classic voice, your own speech server's included, and also covers Local Live, Qwen Live, Gemini Live and Grok Live. Applies to the next conversation.", table: .voice) + " " + AppLocalization.string("With Classic push to talk, the button interrupts instead, on headphones too.", table: .voice) + " " + AppLocalization.string("Calls from Hermes don't use it, so their voice starts right away.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                SettingsRowScopeLine("Talk over Hermes on the speaker", in: "Calls")
            }
            Toggle("Keep phone awake during voice conversations", isOn: $keepScreenAwake)
            Text("The screen stays on while a voice conversation is open, including the live voice modes. When off, the phone locks on its usual timer: live voice calls keep going in the background, and a classic voice conversation does too with Keep Listening When Locked on. Applies to this device.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Toggle("Animate the call orb", isOn: $animateCallOrb)
                .accessibilityIdentifier("voice.animateCallOrb")
                .accessibilityHint("The orb on the live call screen moves with the call. Turn this off for a still orb that uses less battery. It also holds still while the phone is hot or Reduce Motion is on. Applies to this device.")
            Text("The orb on the live call screen moves with the call. Turn this off for a still orb that uses less battery. It also holds still while the phone is hot or Reduce Motion is on. Applies to this device.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                // The switch's hint already reads this.
                .accessibilityHidden(true)
        }
    }

    // MARK: Read aloud

    private var readAloudSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Read Aloud"), symbol: "speaker.wave.2", tint: .conduitAccent) {
            Toggle("Read replies aloud", isOn: $readsRepliesAloud)
                .accessibilityIdentifier("voice.readRepliesAloud")
                .accessibilityHint("Reads each reply in the open chat as it arrives, whether you typed or dictated the message, and each new message from the bots of the group room you have open. Stop it from the player or the speaker button. A reading starts only while Conduit is on screen, then carries on with the phone locked.")
            Text("Reads each reply in the open chat as it arrives, whether you typed or dictated the message, and each new message from the bots of the group room you have open. Stop it from the player or the speaker button. A reading starts only while Conduit is on screen, then carries on with the phone locked.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                // The switch's hint already reads this.
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text("Speed")
                    .scaledFont(.subheadline.weight(.semibold))
                Picker("Speed", selection: Binding(
                    get: { ReadAloudSpeed(rawValue: readAloudSpeedRaw) ?? .normal },
                    set: { readAloudSpeedRaw = $0.rawValue }
                )) {
                    ForEach(ReadAloudSpeed.allCases) { speed in
                        Text(verbatim: speed.label).tag(speed)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("voice.readAloudSpeed")
            }
            Text("How fast a reply is read aloud, without changing the voice's pitch. Applies from the next reply read, on this device. Voice conversations always play at normal speed.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            readAloudVoice
        }
    }

    /// The voice Read Aloud reads with: Speaks with, the same page Classic
    /// opens, so a live mode's user needn't switch to Classic to change it.
    @ViewBuilder
    private var readAloudVoice: some View {
        if service.snapshot.capability.isGatewayConnected {
            Button {
                providerPage = .tts
            } label: {
                SettingsLinkRow(title: AppLocalization.string("Speaking voice", table: .voice), value: providerChoiceTitle(.tts))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("voice.readAloudVoice")
            Text(AppLocalization.string("Classic voice speaks with this voice too.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            SettingsRowScopeLine("Speaking voice", in: "Read Aloud", as: keptOnHermes(.tts) ? nil : .profileSynced)
        }
    }

    /// Hermes' `stt.streaming`: words appear while the user speaks.
    private var liveTranscriptionToggle: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Show words while you speak", isOn: Binding(
                get: { service.snapshot.liveTranscription },
                set: { enabled in Task { _ = await service.saveLiveTranscription(enabled) } }
            ))
            .disabled(service.answered != true || service.isLoading)
            Text("Hermes transcribes while you talk, so your words show up as you say them and are ready as soon as you stop. Works with OpenAI, xAI and ElevenLabs speech to text. This is a Hermes setting, so Hermes Desktop and the terminal use it too.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var iPhoneVoiceDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(AppLocalization.string("Replies are spoken with the voices built into iOS, on this iPhone. Nothing to set up or pay for on Hermes.", table: .voice), systemImage: "iphone")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            IPhoneVoiceSettingsView(onPickedAppLanguageVoice: {
                if actions.runTTSTest != nil, !isRunningTest { runTest(kind: .tts) }
            })
            Text(verbatim: SystemSettings.worded(
                iPhone: AppLocalization.string("Conduit uses the best voice installed for the reply's language, or the one you pick. Siri's own voices aren't open to apps, and Premium voices come closest: search iPhone Settings for “Voices” to download them.", table: .voice),
                iPad: AppLocalization.string("Conduit uses the best voice installed for the reply's language, or the one you pick. Siri's own voices aren't open to apps, and Premium voices come closest: search iPad Settings for “Voices” to download them.", table: .voice),
                mac: AppLocalization.string("Conduit uses the best voice installed for the reply's language, or the one you pick. Siri's own voices aren't open to apps, and Premium voices come closest: search System Settings for “Voices” to download them.", table: .voice)
            ))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var appleOnDeviceDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            let isReady = appleSpeechAvailability.isReady
            SettingsMetricRow(
                label: AppLocalization.string("Readiness", table: .voice),
                value: appleSpeechAvailability.title,
                valueColor: isReady ? .green : (appleSpeechAvailability.canAttemptRecognition ? .orange : .secondary),
                statusDot: isReady ? .green : nil
            )
            Label("Uses Apple's system-managed speech model. Captured audio stays on this iPhone.", systemImage: "iphone")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            if let localeIdentifier = appleSpeechAvailability.localeIdentifier {
                Text("Language: \(Locale.current.localizedString(forIdentifier: localeIdentifier) ?? localeIdentifier)")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            switch appleSpeechAvailability {
            case .ready:
                EmptyView()
            case .permissionRequired:
                Text(verbatim: SystemSettings.worded(
                    iPhone: AppLocalization.string("Enable Speech Recognition in Settings > Conduit > Speech Recognition, then retry selecting \"On this iPhone\".", table: .voice),
                    iPad: AppLocalization.string("Enable Speech Recognition in Settings > Conduit > Speech Recognition, then retry selecting \"On this iPhone\".", table: .voice),
                    mac: AppLocalization.string("Enable Speech Recognition in System Settings → Privacy & Security → Speech Recognition, then retry selecting \"On this iPhone\".", table: .voice)
                ))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            case .permissionDenied:
                Text(verbatim: SystemSettings.worded(
                    iPhone: AppLocalization.string("Speech Recognition permission was denied. Please enable it in Settings > Conduit > Speech Recognition."),
                    iPad: AppLocalization.string("Speech Recognition permission was denied. Please enable it in Settings > Conduit > Speech Recognition."),
                    mac: AppLocalization.string("Speech Recognition permission was denied. Please enable it in System Settings → Privacy & Security → Speech Recognition.")
                ))
                    .scaledFont(.caption)
                    .foregroundStyle(.orange)
            case .unsupported:
                Text("On-device speech recognition is not available for your current language locale.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func providerDetail(_ provider: VoiceProviderConfiguration) -> some View {
        let descriptor = provider.descriptor
        if let readiness = provider.readiness {
            let isReady = readiness.status.caseInsensitiveCompare("ready") == .orderedSame
            SettingsMetricRow(
                label: AppLocalization.string("Readiness", table: .voice),
                value: readiness.statusLabel,
                valueColor: isReady ? .green : .secondary,
                statusDot: isReady ? .green : nil
            )
            ForEach(Self.keyGroups(readiness.requiredCredentials)) { group in
                VoiceAPIKeyRow(service: service, keys: group.keys, note: group.note)
            }
        }
        if descriptor.id == "local", descriptor.kind == .stt {
            Label("Runs on the Hermes host using its local Whisper installation—not on this iPhone.", systemImage: "server.rack")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
        if descriptor.supportsStreaming {
            Label("Streams speech as it is generated", systemImage: "waveform.path.ecg")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
        if !descriptor.models.isEmpty {
            Text(AppLocalization.string("Suggested models: ", table: .voice) + descriptor.models.joined(separator: ", "))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
        if !descriptor.voices.isEmpty {
            Text(AppLocalization.string("Suggested voices: ", table: .voice) + descriptor.voices.joined(separator: ", "))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }

        // OpenAI's own speech leaves its address to the OpenAI-compatible
        // service choice, the one place another server is set.
        let ownServerKeys: Set<String> = descriptor.id == Self.openAITTSProviderID && descriptor.kind == .tts
            ? ["tts.openai.base_url", "tts.openai.pcm_sample_rate"] : []
        ForEach(provider.fields.filter { !ownServerKeys.contains($0.key) }) { field in
            VoiceProviderFieldEditor(
                field: field,
                value: Binding(
                    get: { values[field.key] ?? service.snapshot.values[field.key] ?? field.defaultValue },
                    set: { values[field.key] = $0 }
                ),
                isSaving: savingField == field.key,
                // A kept value may be stale, and a kept address has no user
                // or password to write back (#1533).
                ready: service.answered == true,
                save: { value in await save(value: value, field: field) }
            )
        }
    }

    /// One row per key Hermes reads, with variables it reads in order kept
    /// together, so a save goes to the one it reads first and a shared
    /// fallback (OPENAI_API_KEY, also used for chat) is never overwritten.
    static func keyGroups(_ credentials: [VoiceCredentialStatus]) -> [VoiceKeyGroup] {
        var groups: [VoiceKeyGroup] = []
        for credential in credentials {
            let keys = [openAIVoiceKeys, geminiKeys].first { $0.contains(credential.key) } ?? [credential.key]
            let note = credential.description == credential.key ? nil : credential.description
            if let index = groups.firstIndex(where: { $0.keys == keys }) {
                if groups[index].note == nil, let note { groups[index] = .init(keys: keys, note: note) }
                continue
            }
            groups.append(.init(keys: keys, note: note))
        }
        return groups
    }

    private var spokenControlsSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Spoken Controls", table: .voice), symbol: "text.bubble", tint: .conduitAura) {
            Text("Phrases you can say during a Voice conversation. A phrase matches only when it is the entire spoken utterance — the same words inside a longer sentence do nothing.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            SpokenPhraseListEditor(
                title: AppLocalization.string("Stop Phrases", table: .voice),
                purposeText: AppLocalization.string("Cancel the current response and keep Voice open.", table: .voice),
                initialPhrases: stopPhrasesShown,
                onChange: { phrases in
                    _ = setStopPhrases(phrases)
                    // Kept current, so the host's list matches it after
                    // the save and doesn't reseed the editor.
                    stopPhrasesShown = phrases
                    stopPhrasesCustomized = Self.isCustomStopList(phrases)
                }
            )
            .id(phraseEditorsGeneration)
            SpokenPhraseListEditor(
                title: AppLocalization.string("End Conversation Phrases", table: .voice),
                purposeText: AppLocalization.string("Close the Voice conversation completely.", table: .voice),
                initialPhrases: endPhrasesShown,
                onChange: { phrases in
                    _ = setEndConversationPhrases(phrases)
                    endPhrasesShown = phrases
                    endPhrasesCustomized = Self.isCustomEndList(phrases)
                }
            )
            .id(phraseEditorsGeneration)
            Text("The built-in phrases are in the app language. Once you edit a list, it stays as you left it.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if stopPhrasesCustomized || endPhrasesCustomized {
                Button {
                    let stop = VoiceSpokenCommandDefaults.stopPhrases
                    let end = VoiceSpokenCommandDefaults.endConversationPhrases
                    // Disconnected, nothing is saved: keep showing the
                    // user's lists rather than claim a reset.
                    guard setStopPhrases(stop), setEndConversationPhrases(end) else { return }
                    stopPhrasesShown = stop
                    endPhrasesShown = end
                    phraseEditorsGeneration += 1
                    stopPhrasesCustomized = false
                    endPhrasesCustomized = false
                } label: {
                    Label(AppLocalization.string("Use the built-in phrases", table: .voice), systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.settings)
                .accessibilityIdentifier("voice.spokenPhrasesReset")
            }
        }
    }

    /// A list is the user's own when saving it wouldn't go back to
    /// following the app language (an emptied list counts).
    private static func isCustomStopList(_ phrases: [String]) -> Bool {
        VoiceSpokenCommands.storedPhrases(phrases, builtIns: VoiceSpokenCommandDefaults.stopPhrases) != nil
    }

    private static func isCustomEndList(_ phrases: [String]) -> Bool {
        VoiceSpokenCommands.storedPhrases(phrases, builtIns: VoiceSpokenCommandDefaults.endConversationPhrases) != nil
    }

    @ViewBuilder
    private var wakeSection: some View {
        if let wake {
            // Keyed by profile: the section's state is seeded from the
            // model once, so another profile must get a fresh section.
            WakePhraseSettingsSection(model: wake)
                .id(service.profile)
        }
    }

    private var profileDisplayName: String {
        if let profileName, !profileName.isEmpty { return profileName }
        return service.profile == "default" ? AppLocalization.string("Default profile", table: .voice) : service.profile.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private func selectedProvider(_ kind: VoiceProviderDescriptor.Kind) -> String {
        kind == .stt ? service.snapshot.selectedSTTProvider : service.snapshot.selectedTTSProvider
    }

    private func selectedProviderChoice(_ kind: VoiceProviderDescriptor.Kind) -> String {
        guard kind == .stt else {
            switch resolvedSpeechOutput {
            case .onDevice: return Self.iPhoneVoiceProviderID
            case .speechServer: return Self.speechServerVoiceProviderID
            case .hermes:
                // OpenAI's provider aimed at another address is the
                // OpenAI-compatible service choice.
                let provider = selectedProvider(kind)
                if provider == Self.openAITTSProviderID, Self.isOwnVoiceServer(savedBaseURL) {
                    return Self.compatibleProviderID
                }
                return provider
            }
        }
        switch transcriptionMode {
        case .appleOnDevice: return Self.appleProviderID
        case .speechServer: return Self.speechServerProviderID
        case .hermes: return selectedProvider(kind)
        }
    }

    private var supportsSelectedTranscription: Bool {
        switch transcriptionMode {
        case .appleOnDevice: return appleSpeechAvailability.canAttemptRecognition
        case .speechServer: return true
        case .hermes: return service.snapshot.capability.supportsTranscription
        }
    }

    private func selectProvider(_ provider: String, kind: VoiceProviderDescriptor.Kind, force: Bool = false) {
        // `force` re-runs a selection already shown, to ask iOS again.
        guard savingField == nil, force || provider != selectedProviderChoice(kind) else { return }
        Task { await applyProvider(provider, kind: kind) }
    }

    private func applyProvider(_ provider: String, kind: VoiceProviderDescriptor.Kind) async {
        savingField = "\(kind.rawValue).provider"
        defer { savingField = nil }
        if kind == .stt, provider == Self.appleProviderID {
            let selected = await setTranscriptionMode(.appleOnDevice)
            appleSpeechAvailability = AppleOnDeviceSpeechTranscriber.currentAvailability()
            microphonePermission = AVAudioApplication.shared.recordPermission
            if selected {
                transcriptionMode = .appleOnDevice
                transcriptionModeChosen = true
                testStatus = nil
            } else if case .permissionRequired = appleSpeechAvailability {
                testStatus = SystemSettings.worded(
                    iPhone: AppLocalization.string("Enable Speech Recognition in Settings > Conduit > Speech Recognition, then retry selecting \"On this iPhone\".", table: .voice),
                    iPad: AppLocalization.string("Enable Speech Recognition in Settings > Conduit > Speech Recognition, then retry selecting \"On this iPhone\".", table: .voice),
                    mac: AppLocalization.string("Enable Speech Recognition in System Settings → Privacy & Security → Speech Recognition, then retry selecting \"On this iPhone\".", table: .voice)
                )
            } else if case .permissionDenied = appleSpeechAvailability {
                testStatus = SystemSettings.worded(
                    iPhone: AppLocalization.string("Speech Recognition permission was denied. Please enable it in Settings > Conduit > Speech Recognition."),
                    iPad: AppLocalization.string("Speech Recognition permission was denied. Please enable it in Settings > Conduit > Speech Recognition."),
                    mac: AppLocalization.string("Speech Recognition permission was denied. Please enable it in System Settings → Privacy & Security → Speech Recognition.")
                )
            } else if case .unsupported = appleSpeechAvailability {
                testStatus = AppLocalization.string("On-device speech recognition is not available for your current language locale.")
            }
        } else if kind == .stt, provider == Self.speechServerProviderID {
            if await setTranscriptionMode(.speechServer) {
                transcriptionMode = .speechServer
                transcriptionModeChosen = true
                testStatus = nil
            }
        } else if kind == .tts, provider == Self.iPhoneVoiceProviderID {
            if await setSpeechOutput(.onDevice) {
                speechOutputChoice = .onDevice
                testStatus = nil
            } else {
                testStatus = AppLocalization.string("Connect to Hermes to configure voice for this profile.")
            }
        } else if kind == .tts, provider == Self.speechServerVoiceProviderID {
            if await setSpeechOutput(.speechServer) {
                speechOutputChoice = .speechServer
                testStatus = nil
            } else {
                testStatus = AppLocalization.string("Connect to Hermes to configure voice for this profile.")
            }
        } else {
            let providerSaved: Bool
            if provider == selectedProvider(kind) {
                providerSaved = true
            } else {
                providerSaved = await service.saveProvider(provider, kind: kind)
            }
            if providerSaved, kind == .stt {
                if (await setTranscriptionMode(.hermes)) {
                    transcriptionMode = .hermes
                    transcriptionModeChosen = true
                }
            }
            if providerSaved, kind == .tts {
                if await setSpeechOutput(.hermes) {
                    speechOutputChoice = .hermes
                    testStatus = nil
                } else {
                    testStatus = AppLocalization.string("Connect to Hermes to configure voice for this profile.")
                }
            }
        }
    }

    private func providerName(_ id: String, kind: VoiceProviderDescriptor.Kind) -> String {
        let providers = kind == .stt ? service.snapshot.sttProviders : service.snapshot.ttsProviders
        if let descriptor = providers.first(where: { $0.descriptor.id == id })?.descriptor { return descriptor.displayName }
        if let descriptor = VoiceConfigurationParser.catalogDescriptor(id: id, kind: kind) { return descriptor.displayName }
        return id.isEmpty ? AppLocalization.string("Not chosen", table: .voice) : id.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private func load() async {
        appleSpeechAvailability = AppleOnDeviceSpeechTranscriber.currentAvailability()
        microphonePermission = AVAudioApplication.shared.recordPermission
        let shown = service.snapshot.values
        await service.reload(hermesConnected: hermesConnected)
        values = Self.answeredValues(service.snapshot.values, shown: shown, fields: values)
        if resolvedSpeechOutput == .speechServer, service.speechServerVoice == nil {
            _ = await service.speechServerVoiceStatus()
        }
    }

    /// Hermes' answer over the provider fields (#1533): one changed here
    /// since the page asked keeps its text, typed or saving; every other
    /// takes Hermes' value.
    static func answeredValues(_ answered: [String: String], shown: [String: String], fields: [String: String]) -> [String: String] {
        var values = answered
        for (key, text) in fields where text != shown[key] { values[key] = text }
        return values
    }

    private func save(value: String, field: VoiceTypedField) async {
        savingField = field.key
        _ = await service.save(value: value, for: field.key)
        // Re-sync the draft with the confirmed server state either way: a
        // canonicalized value ("1,5" → "1.5") or a removed override
        // (blank → the field default) is what the editor should show, and
        // a failed save restores the server value so the field never
        // claims an unpersisted edit.
        values[field.key] = service.snapshot.values[field.key] ?? field.defaultValue
        savingField = nil
    }

    private func runTest(kind: VoiceProviderDescriptor.Kind) {
        let action = kind == .stt ? actions.runASRTest : actions.runTTSTest
        guard let action else { return }
        Task {
            isRunningTest = true
            isRecordingASRTest = kind == .stt
            testStatus = kind == .stt ? AppLocalization.string("Listening for a short test…", table: .voice) : AppLocalization.string("Starting speech playback…", table: .voice)
            let result = await action()
            if kind == .stt, transcriptionMode == .appleOnDevice {
                appleSpeechAvailability = AppleOnDeviceSpeechTranscriber.currentAvailability()
            }
            testStatus = result.message
            isRecordingASRTest = false
            isRunningTest = false
        }
    }

    private static let appleProviderID = "apple_on_device"
    private static let speechServerProviderID = "conduit_speech_server"
    private static let iPhoneVoiceProviderID = "conduit_iphone_voice"
    private static let speechServerVoiceProviderID = "conduit_speech_server_voice"
}

/// Variables Hermes reads in order for one key, shown as one row.
struct VoiceKeyGroup: Equatable, Identifiable {
    let keys: [String]
    let note: String?
    var id: String { keys.joined(separator: ",") }
}

/// Compact phrase-list editor for one spoken-command category: view, add,
/// edit, and delete entries, including down to an empty list (which disables
/// that command category — defaults are not forced back). Every save
/// canonicalizes through `VoiceSpokenCommands` so duplicates and blanks never
/// reach persistence.
struct WakePhraseSettingsModel {
    var phrases: [String]
    var suggestedPhrase: String
    var startsFreshConversation: Bool
    /// Device-wide, shared by every profile's wake phrases.
    var listensOnCarPlay: Bool
    /// Device-wide: keep listening while another app plays audio.
    var listensOverOtherAudio: Bool
    /// Wake is waiting for another app's audio to stop.
    var isPausedForOtherAudio: Bool
    var failure: String?
    var save: (_ phrases: [String], _ startsFreshConversation: Bool) -> Void
    var setListensOnCarPlay: (Bool) -> Void
    var setListensOverOtherAudio: (Bool) -> Void
    /// Every profile's phrases as the listener gets them, with this one's
    /// replaced by the edited list, so the language cap matches it.
    var listenedPhrases: ([String]) -> [String] = { $0.filter(WakePhraseMatcher.isUsable) }
}

/// Foreground wake phrase for this profile (#174). Device-local: phrases
/// are stored per dashboard and profile on this iPhone only.
private struct WakePhraseSettingsSection: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let model: WakePhraseSettingsModel
    @State private var phrases: [String]
    @State private var startsFresh: Bool
    @State private var listensOnCarPlay: Bool
    @State private var listensOverOtherAudio: Bool
    /// Optimistic: stays on while the permission prompt is up.
    @State private var isEnabled: Bool
    @State private var isRequestingPermission = false
    @State private var permissionDenied = false
    /// What's said beside each phrase about its language, worked out when
    /// the phrases change: it builds speech recognizers to ask.
    @State private var languageNotes: [String: (text: String, isUnheard: Bool)] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: WakePhraseSettingsModel) {
        self.model = model
        _phrases = State(initialValue: model.phrases)
        _startsFresh = State(initialValue: model.startsFreshConversation)
        _listensOnCarPlay = State(initialValue: model.listensOnCarPlay)
        _listensOverOtherAudio = State(initialValue: model.listensOverOtherAudio)
        _isEnabled = State(initialValue: !model.phrases.isEmpty)
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Wake phrase", table: .voice), symbol: "ear.and.waveform", tint: .conduitAura) {
            Toggle("Listen for a wake phrase", isOn: Binding(
                get: { isEnabled },
                set: { enabled in
                    isEnabled = enabled
                    if enabled { enable() } else { save([]) }
                }
            ))
            .disabled(isRequestingPermission)
            Text("Say the phrase while Conduit is open to start voice on this profile, in whichever voice mode it uses. Listening runs on this iPhone, stops during calls and in the background, and the microphone indicator stays on while it listens.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if permissionDenied {
                Label("Allow Microphone and Speech Recognition for Conduit in Settings to use a wake phrase.", systemImage: "exclamationmark.triangle")
                    .scaledFont(.caption)
                    .foregroundStyle(.orange)
            }
            if !phrases.isEmpty {
                SpokenPhraseListEditor(
                    title: AppLocalization.string("Wake phrases", table: .voice),
                    purposeText: AppLocalization.string("Use at least two words, such as \"\(model.suggestedPhrase)\". Add a second spelling if Conduit mishears a name.", table: .voice),
                    initialPhrases: phrases,
                    onChange: { save($0) }
                )
                .id(phrases)
                if phrases.contains(where: { !WakePhraseMatcher.isUsable($0) }) {
                    Label("Phrases with a single word are ignored.", systemImage: "exclamationmark.circle")
                        .scaledFont(.caption)
                        .foregroundStyle(.orange)
                }
                // A phrase in another writing system is heard by a
                // recognizer for its own language, when this iPhone has one.
                ForEach(phrases.filter(WakePhraseMatcher.isUsable), id: \.self) { phrase in
                    if let note = languageNotes[phrase] {
                        Label(note.text, systemImage: note.isUnheard ? "exclamationmark.circle" : "globe")
                            .scaledFont(.caption)
                            .foregroundStyle(note.isUnheard ? Color.orange : Color.secondary)
                    }
                }
                Toggle("Start a new conversation", isOn: Binding(
                    get: { startsFresh },
                    set: { value in
                        startsFresh = value
                        model.save(phrases, value)
                    }
                ))
                .accessibilityHint(Text(verbatim: AppLocalization.string("Off: the phrase continues the chat you were in last, as the chat's voice button does, and the call starts knowing what was said there. On: each phrase starts a new conversation.", table: .voice)))
                Text(verbatim: AppLocalization.string("Off: the phrase continues the chat you were in last, as the chat's voice button does, and the call starts knowing what was said there. On: each phrase starts a new conversation.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Toggle("Listen on CarPlay", isOn: Binding(
                    get: { listensOnCarPlay },
                    set: { value in
                        listensOnCarPlay = value
                        model.setListensOnCarPlay(value)
                    }
                ))
                .accessibilityHint(Text("On CarPlay, wake listens through the iPhone's microphone so music keeps playing normally in the car. Turn this off if the phrase is missed or music sounds wrong."))
                Text("On CarPlay, wake listens through the iPhone's microphone so music keeps playing normally in the car. Turn this off if the phrase is missed or music sounds wrong.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                SettingsRowScopeLine("Listen on CarPlay", in: "Wake phrase")
                Toggle("Listen while other audio plays", isOn: Binding(
                    get: { listensOverOtherAudio },
                    set: { value in
                        listensOverOtherAudio = value
                        model.setListensOverOtherAudio(value)
                    }
                ))
                .accessibilityHint(Text("Off: wake pauses while another app plays music or a podcast, and listens again once it stops. On: wake keeps listening, but iOS may play that audio in mono or cut it out briefly."))
                Text("Off: wake pauses while another app plays music or a podcast, and listens again once it stops. On: wake keeps listening, but iOS may play that audio in mono or cut it out briefly.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                SettingsRowScopeLine("Listen while other audio plays", in: "Wake phrase")
                if model.isPausedForOtherAudio {
                    Label("Paused while another app plays audio. Wake listens again when it stops.", systemImage: "pause.circle")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                if let failure = model.failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .scaledFont(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Text("Siri remains the supported way to begin a voice conversation from the Lock Screen.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear { updateLanguageNotes() }
        .onChange(of: phrases) { _, _ in updateLanguageNotes() }
        // Another profile's phrases can change which languages fit the cap.
        .onChange(of: model.listenedPhrases(phrases)) { _, _ in updateLanguageNotes() }
        // Follow changes made elsewhere while this page stays open.
        .onChange(of: model.phrases) { _, newPhrases in
            guard !isRequestingPermission, newPhrases != phrases else { return }
            phrases = newPhrases
            isEnabled = !newPhrases.isEmpty
        }
        .onChange(of: model.startsFreshConversation) { _, value in
            startsFresh = value
        }
        .onChange(of: model.listensOnCarPlay) { _, value in
            listensOnCarPlay = value
        }
        .onChange(of: model.listensOverOtherAudio) { _, value in
            listensOverOtherAudio = value
        }
    }

    private func updateLanguageNotes() {
        let usable = phrases.filter(WakePhraseMatcher.isUsable)
        // The cap counts other profiles' languages too, in the listener's order.
        let listened = model.listenedPhrases(phrases)
        // Each phrase's recognizer is looked up once.
        let locales = Dictionary(listened.map { ($0, WakeSpeechLocale.locale(for: $0)) }, uniquingKeysWith: { first, _ in first })
        let localeFor: (String) -> Locale? = { locales[$0] ?? WakeSpeechLocale.locale(for: $0) }
        var notes: [String: (text: String, isUnheard: Bool)] = [:]
        for phrase in usable {
            notes[phrase] = WakeSpeechLocale.note(for: phrase, among: listened, localeFor: localeFor)
        }
        languageNotes = notes
    }

    private func enable() {
        isRequestingPermission = true
        Task { @MainActor in
            let granted = await AppleSpeechWakeWordService.requestPermissions()
            isRequestingPermission = false
            permissionDenied = !granted
            guard granted else {
                isEnabled = false
                return
            }
            save([model.suggestedPhrase])
        }
    }

    private func save(_ updated: [String]) {
        let canonical = VoiceSpokenCommands.canonicalizedPhraseList(updated)
        // Animated only when the switch reveals or hides the phrase rows,
        // not on each phrase edit.
        let reveals = canonical.isEmpty != phrases.isEmpty
        withAnimation(reveals ? ConduitMotion.ease(reduceMotion: reduceMotion) : nil) {
            phrases = canonical
            isEnabled = !canonical.isEmpty
        }
        model.save(canonical, startsFresh)
    }
}

private struct SpokenPhraseListEditor: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let title: String
    let purposeText: String
    let initialPhrases: [String]
    let onChange: ([String]) -> Void

    @State private var phrases: [String]
    @State private var draft = ""
    @State private var editingIndex: Int?

    init(title: String, purposeText: String, initialPhrases: [String], onChange: @escaping ([String]) -> Void) {
        self.title = title
        self.purposeText = purposeText
        self.initialPhrases = initialPhrases
        self.onChange = onChange
        // Seed through the same canonicalization the write path uses: a
        // legacy or externally written blob can carry duplicate/non-canonical
        // entries, and the value-identity ForEach requires distinct values.
        _phrases = State(initialValue: VoiceSpokenCommands.canonicalizedPhraseList(initialPhrases))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .scaledFont(.subheadline.weight(.semibold))
            Text(purposeText)
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if phrases.isEmpty {
                Label("No phrases. This spoken command is disabled.", systemImage: "minus.circle")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            // Entries are pairwise distinct after canonicalization, so the
            // value itself is a stable identity across deletes and dedupes.
            ForEach(phrases, id: \.self) { phrase in
                phraseRow(phrase)
            }
            HStack(spacing: 8) {
                TextField(editingIndex == nil ? AppLocalization.string("Add a phrase", table: .voice) : AppLocalization.string("Edit phrase", table: .voice), text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(commitDraft)
                    .accessibilityLabel(Text(editingIndex == nil ? AppLocalization.string("Add \(title)") : AppLocalization.string("Edit \(title)")))
                Button(editingIndex == nil ? AppLocalization.string("Add") : AppLocalization.string("Save"), action: commitDraft)
                    .buttonStyle(.settingsPrimary)
                    .disabled(draftCanonicalized.isEmpty)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var draftCanonicalized: String {
        VoiceSpokenCommands.canonicalized(draft)
    }

    private func phraseRow(_ phrase: String) -> some View {
        HStack(spacing: 10) {
            Text(phrase)
                .scaledFont(.subheadline)
            Spacer()
            SettingsRowMenu(itemName: phrase, onEdit: {
                draft = phrase
                editingIndex = phrases.firstIndex(of: phrase)
            }, onDelete: {
                deletePhrase(phrase)
            })
        }
        .padding(.vertical, 2)
    }

    private func commitDraft() {
        // A draft that canonicalizes to empty ("   ", "!!!") would be
        // dropped by the save-time canonicalization anyway — refuse it here
        // so committing never silently no-ops.
        guard !draftCanonicalized.isEmpty else { return }
        var updated = phrases
        if let editingIndex, phrases.indices.contains(editingIndex) {
            updated[editingIndex] = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            updated.append(draft.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        save(updated)
    }

    private func deletePhrase(_ phrase: String) {
        guard let index = phrases.firstIndex(of: phrase) else { return }
        // Deleting any row discards the current in-progress edit: save()
        // clears the draft and the edit target unconditionally.
        var updated = phrases
        updated.remove(at: index)
        save(updated)
    }

    private func save(_ updated: [String]) {
        let canonical = VoiceSpokenCommands.canonicalizedPhraseList(updated)
        phrases = canonical
        onChange(canonical)
        draft = ""
        editingIndex = nil
    }
}

private struct VoiceProviderFieldEditor: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let field: VoiceTypedField
    @Binding var value: String
    let isSaving: Bool
    /// Hermes answered, so the value shown is its own.
    let ready: Bool
    let save: (String) async -> Void

    /// Mirrors the service-side save guard so out-of-range numbers are
    /// rejected locally before a config round trip.
    private var validationMessage: String? {
        VoiceConfigurationParser.validationMessage(for: value, key: field.key)
    }

    private func saveChoice(_ option: String) {
        Task { await save(option) }
    }

    private var saveHint: Text {
        if let validationMessage {
            return Text("Cannot save. \(validationMessage)")
        }
        return Text("Saves \(field.label) to this Hermes profile.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            switch field.kind {
            case .choice(let options):
                // Saved when picked: Hermes' answer changing the value
                // isn't a pick.
                ConduitMenuPicker(
                    value: value,
                    choices: options.map { (id: $0, title: $0.replacingOccurrences(of: "_", with: " ").capitalized) },
                    onSelect: { picked in
                        guard picked != value else { return }
                        value = picked
                        saveChoice(picked)
                    }
                ) {
                    Text(field.label).foregroundStyle(.secondary)
                }
                .disabled(!ready)
            case .decimal:
                TextField(field.label, text: $value)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submitIfValid)
                    .accessibilityHint(Text(validationMessage ?? field.help))
                    .disabled(!ready)
            case .text:
                TextField(field.label, text: $value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submitIfValid)
                    .accessibilityHint(Text(validationMessage ?? field.help))
                    .disabled(!ready)
            }
            if let validationMessage {
                Text(validationMessage)
                    .scaledFont(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityLabel(Text("Cannot save \(field.label): \(validationMessage)"))
            }
            HStack {
                Text(field.help).scaledFont(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if case .choice = field.kind {
                    EmptyView()
                } else {
                    Button(isSaving ? AppLocalization.string("Saving…") : AppLocalization.string("Save")) { Task { await save(value) } }
                        .scaledFont(.caption.weight(.semibold))
                        .disabled(!ready || isSaving || validationMessage != nil)
                        .accessibilityHint(saveHint)
                }
            }
        }
        .padding(.vertical, 3)
    }

    /// Keyboard submit must respect the same guard as the Save button.
    private func submitIfValid() {
        guard ready, !isSaving, validationMessage == nil else { return }
        Task { await save(value) }
    }
}

/// The big button beside this profile's chats (Chat voice button).
struct ChatVoiceButtonSettingsModel {
    /// The profile's own choice; nil follows the app's.
    var choice: ChatVoiceButtonAction?
    /// The app's choice, named on the "App setting" row.
    var appChoice: ChatVoiceButtonAction
    /// Returns false when the change couldn't be saved (disconnected).
    var setChoice: (ChatVoiceButtonAction?) -> Bool
}

/// Push to talk in Classic voice (#886) on this profile.
struct VoicePushToTalkSettingsModel {
    var enabled: Bool
    /// Returns false when the change couldn't be saved (disconnected).
    var setEnabled: (Bool) -> Bool
}

/// How long a pause ends a Classic voice turn on this profile (issue 5268).
struct VoiceTurnPauseSettingsModel {
    var choice: VoiceTurnPause
    /// Returns false when the change couldn't be saved (disconnected).
    var setChoice: (VoiceTurnPause) -> Bool
}

/// "Keep listening when locked" for classic Voice on this profile.
struct VoiceLockedListeningSettingsModel {
    var enabled: Bool
    /// Returns false when the change couldn't be saved (disconnected).
    var setEnabled: (Bool) -> Bool
}

/// Talking over Classic voice replies on the loudspeaker (echo-cancelling
/// audio). The same per-profile setting as the live modes' speaker barge-in.
struct VoiceSpeakerTalkOverSettingsModel {
    var enabled: Bool
    var setEnabled: (Bool) -> Void
}

/// Live calls that ended but haven't reached the Hermes host yet.
struct VoiceCallSaveStatusModel {
    var pendingCount: Int
    /// The host answered that it can't store voice calls.
    var blocked: Bool
    var isSaving: Bool
    /// What the last Save Now did, when calls are still waiting after it.
    var lastResult: String? = nil
    /// Saves wait while a live call runs: a save would stall it.
    var isWaitingOnCall: Bool = false
    var saveNow: () async -> Void
}

struct VoiceCallSaveStatusSection: View {
    let model: VoiceCallSaveStatusModel

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Unsaved voice calls", table: .voice), symbol: "exclamationmark.icloud", tint: .orange) {
            Text(AppLocalization.string("Voice calls waiting to save: \(model.pendingCount)", table: .voice))
                .scaledFont(.subheadline.weight(.semibold))
            Text(model.blocked
                 ? PluginUpdateAsk.text(
                     AppLocalization.string("Your Hermes server can't save voice calls yet. Install or update the Hermes notifier plugin on your Hermes server, then tap Save Now.", table: .voice),
                     lead: AppLocalization.string("Your Hermes server can't save voice calls yet.", table: .voice)
                 )
                 : AppLocalization.string("These calls are kept on this device and Conduit retries them automatically. It keeps up to 20 calls, and a call that still hasn't saved after 7 days is dropped.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Button {
                Task { await model.saveNow() }
            } label: {
                Label(model.isSaving ? AppLocalization.string("Saving…") : AppLocalization.string("Save Now", table: .voice), systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6).frame(minHeight: 44)
            }
            .disabled(model.isSaving || model.isWaitingOnCall)
            .conduitGlassControl(cornerRadius: 16, tint: .orange.opacity(0.14))
            if model.isWaitingOnCall {
                Text(AppLocalization.string("Calls save once the live call ends."))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            } else if let result = model.lastResult, !model.isSaving {
                Text(result)
                    .scaledFont(.caption)
                    .foregroundStyle(.primary)
            }
        }
    }
}

/// What each mode is, under the Voice mode picker.
private extension VoiceModeChoice {
    var summary: String {
        switch self {
        case .classic:
            return AppLocalization.string("Hermes listens and replies with the speech to text and assistant voice set up above. Works with any Hermes server.", table: .voice)
        case .gemini:
            return AppLocalization.string("A real-time conversation with Gemini that hands the work to Hermes. Needs the Hermes notifier plugin and a Gemini key on your Hermes server.", table: .voice)
        case .qwen:
            return AppLocalization.string("A real-time conversation with Qwen that hands the work to Hermes. Needs the Hermes notifier plugin and a Qwen key on your Hermes server.", table: .voice)
        case .gpt:
            return AppLocalization.string("A real-time conversation on your Hermes server's ChatGPT sign-in that hands the work to Hermes. Needs the Hermes notifier plugin.", table: .voice)
        case .grok:
            return AppLocalization.string("A real-time conversation with Grok through your Hermes server's SuperGrok sign-in that hands the work to Hermes. Needs the Hermes notifier plugin.", table: .voice)
        case .local:
            return AppLocalization.string("A real-time conversation through a speech server you run, with a fast model of your choosing that hands the work to Hermes. Needs the Hermes notifier plugin.", table: .voice)
        }
    }
}
