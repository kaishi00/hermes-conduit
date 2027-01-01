//
//  GeminiLiveViews.swift
//  Conduit
//
//  Gemini Live voice mode: its Voice settings section and its sheet.
//

import SwiftUI

/// A live voice mode's status line on Voice settings: whether a call can
/// start, as its check last said, kept on the phone so the line opens on it
/// (#1533). A check that fails says why, as before, and isn't kept.
struct LiveVoiceStatusLine: Equatable {
    var text: String
    var isAvailable: Bool

    init(text: String, isAvailable: Bool) {
        self.text = text
        self.isAvailable = isAvailable
    }

    init?(answer: [String: Any]) {
        guard let text = answer["line"] as? String, let isAvailable = answer["available"] as? Bool else { return nil }
        self.init(text: text, isAvailable: isAvailable)
    }

    var answer: [String: Any] { ["line": text, "available": isAvailable] }
}

/// What Voice settings needs to show the Gemini Live option.
struct GeminiLiveSettingsModel {
    var enabled: Bool
    var setEnabled: (Bool) -> Void
    /// Asks the Hermes host whether it can serve Gemini Live.
    var checkAvailability: () async -> Result<GeminiLiveAvailability, Error>
    var search: GeminiLiveSearchMode = .automatic
    var setSearch: (GeminiLiveSearchMode) -> Void = { _ in }
    /// Prebuilt voice name; nil is Gemini's default voice.
    var voice: String? = nil
    var setVoice: (String?) -> Void = { _ in }
    /// How much Gemini thinks before it answers. Gemini only.
    var thinking: GeminiLiveThinking = .standard
    var setThinking: (GeminiLiveThinking) -> Void = { _ in }
    var memory: Bool = false
    var setMemory: (Bool) -> Void = { _ in }
    var watchMemoryPending: Bool = false
    var personality: Bool = false
    var setPersonality: (Bool) -> Void = { _ in }
    /// Save calls to the Hermes host's session history (Sessions > Voice).
    var saveCalls: Bool = true
    var setSaveCalls: (Bool) -> Void = { _ in }
    /// Talk over the model on the loudspeaker (echo-cancelling audio).
    var speakerBargeIn: Bool = false
    var setSpeakerBargeIn: (Bool) -> Void = { _ in }
    var provider: LiveVoiceModeName = .geminiLive
    /// The status line as its last check said, kept on the phone (#1533).
    var keptStatus: LiveVoiceStatusLine? = nil
    var keepStatus: (LiveVoiceStatusLine) -> Void = { _ in }
}

struct GeminiLiveSettingsSection: View {
    let model: GeminiLiveSettingsModel
    /// Off when Voice settings picks the mode with its own picker: the
    /// section then only shows this mode's settings.
    let showsModeToggle: Bool
    @State private var enabled: Bool
    @State private var search: GeminiLiveSearchMode
    /// Empty is Gemini's default voice (a Picker tag can't be nil).
    @State private var voice: String
    @State private var thinking: GeminiLiveThinking
    @State private var memory: Bool
    @State private var personality: Bool
    @State private var saveCalls: Bool
    @State private var speakerBargeIn: Bool
    @State private var status: String?
    @State private var isAvailable: Bool?
    @State private var isChecking = false

    init(model: GeminiLiveSettingsModel, showsModeToggle: Bool = false) {
        self.model = model
        self.showsModeToggle = showsModeToggle
        // Shown by the mode picker only once this mode is picked, maybe
        // a render before the model catches up.
        _enabled = State(initialValue: model.enabled || !showsModeToggle)
        _search = State(initialValue: model.search)
        _voice = State(initialValue: model.voice ?? "")
        _thinking = State(initialValue: model.thinking)
        _memory = State(initialValue: model.memory)
        _personality = State(initialValue: model.personality)
        _saveCalls = State(initialValue: model.saveCalls)
        _speakerBargeIn = State(initialValue: model.speakerBargeIn)
        _status = State(initialValue: model.keptStatus?.text)
        _isAvailable = State(initialValue: model.keptStatus?.isAvailable)
    }

    private var voiceChoices: [(id: String, title: String)] {
        var choices = [(id: "", title: AppLocalization.string("Gemini default", table: .voice))]
        choices += GeminiLiveVoice.all.map { (id: $0.name, title: "\($0.name) · \($0.style)") }
        // A voice saved by a newer build that this one doesn't list.
        if !voice.isEmpty, !GeminiLiveVoice.all.contains(where: { $0.name == voice }) {
            choices.append((id: voice, title: voice))
        }
        return choices
    }

    var body: some View {
        ConduitSettingsSection(title: model.provider.displayName, symbol: "waveform.badge.mic", tint: .conduitAura) {
            if showsModeToggle {
                Toggle("Use Gemini Live for voice", isOn: Binding(
                    get: { enabled },
                    set: { requested in
                        enabled = requested
                        model.setEnabled(requested)
                        if requested { Task { await check() } }
                    }
                ))
            }
            Text(model.provider == .qwenLive ? AppLocalization.string("Qwen Live talks with you while Hermes runs jobs. Your iPhone or Watch connects directly to the provider with a short-lived credential, and the API key stays on your server; a Bailian Token Plan key is the one exception.", table: .voice) : AppLocalization.string("Talk with Gemini Live instead of the Hermes speech pipeline. Hermes still does the work: Gemini starts background jobs on this profile and tells you their results. The API key stays on your Hermes server. Gemini answers what Hermes asks you only with what you say, and approves a command only on your yes.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            LiveVoiceSetupLink(mode: model.provider == .qwenLive ? .qwen : .gemini)
            LiveVoiceConsentRow(mode: model.provider)
            if enabled {
                HStack(spacing: 10) {
                    Circle()
                        .fill(isAvailable == true ? Color.green : (isAvailable == false ? Color.orange : Color.secondary))
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    Text(status ?? AppLocalization.string("Not checked yet"))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                Button {
                    Task { await check() }
                } label: {
                    Label(isChecking ? AppLocalization.string("Checking…") : (model.provider == .qwenLive ? AppLocalization.string("Check Qwen Live", table: .voice) : AppLocalization.string("Check Gemini Live", table: .voice)), systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 44)
                }
                .disabled(isChecking)
                .conduitGlassControl(cornerRadius: 16, tint: .conduitAura.opacity(0.14))
                ConduitMenuPicker(
                    value: search,
                    choices: [
                        (id: GeminiLiveSearchMode.automatic, title: AppLocalization.string("Automatic")),
                        (id: GeminiLiveSearchMode.hermes, title: AppLocalization.string("Hermes web search")),
                    ] + (model.provider == .geminiLive ? [(id: GeminiLiveSearchMode.google, title: AppLocalization.string("Google Search"))] : []) + [
                        (id: GeminiLiveSearchMode.off, title: AppLocalization.string("Off")),
                    ],
                    onSelect: { chosen in
                        search = chosen
                        model.setSearch(chosen)
                    }
                ) {
                    Text("Web lookups").foregroundStyle(.secondary)
                }
                Text(model.provider == .qwenLive ? AppLocalization.string("Qwen uses Hermes web search. Native search is disabled while function tools are enabled.", table: .voice) : AppLocalization.string("How Gemini answers quick questions like weather or news. Hermes web search uses the search your Hermes server is set up with (SearXNG, Firecrawl…). Google Search has its own quota on your Gemini key. Automatic uses Hermes when it has a search set up, otherwise Google. Applies to the next conversation.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                if model.provider == .qwenLive {
                    TextField("Voice", text: $voice)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: voice) { _, value in model.setVoice(value.isEmpty ? nil : value) }
                } else {
                    ConduitMenuPicker(
                        value: voice,
                        choices: voiceChoices,
                        onSelect: { chosen in
                            voice = chosen
                            model.setVoice(chosen.isEmpty ? nil : chosen)
                        }
                    ) {
                        Text("Voice").foregroundStyle(.secondary)
                    }
                }
                Text(model.provider == .qwenLive ? AppLocalization.string("The voice Qwen speaks with. Applies to the next conversation.", table: .voice) + " " + AppLocalization.string("On a Bailian (百炼) Token Plan, Qwen speaks the plan's own voices (longanqian unless your Hermes server sets another) and takes no photos. If the plan can't give a short-lived credential, your iPhone or Watch uses the plan key for the call.", table: .voice) : AppLocalization.string("The voice Gemini speaks with. Applies to the next conversation.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                if model.provider == .geminiLive {
                    ConduitMenuPicker(
                        value: thinking,
                        choices: [
                            (id: GeminiLiveThinking.off, title: AppLocalization.string("Off")),
                            (id: GeminiLiveThinking.low, title: AppLocalization.string("Low")),
                            (id: GeminiLiveThinking.medium, title: AppLocalization.string("Medium")),
                            (id: GeminiLiveThinking.high, title: AppLocalization.string("High")),
                        ],
                        onSelect: { chosen in
                            thinking = chosen
                            model.setThinking(chosen)
                        }
                    ) {
                        Text(AppLocalization.string("Thinking (setting)")).foregroundStyle(.secondary)
                    }
                    Text(AppLocalization.string("Lets Gemini think before it answers, so it hands more of your requests to Hermes and does better at tasks with several steps. Higher levels think longer, so replies take a little longer to start. Off answers fastest. Applies to the next conversation.", table: .voice))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Use Hermes memory", isOn: Binding(
                    get: { memory },
                    set: { requested in
                        memory = requested
                        model.setMemory(requested)
                    }
                ))
                Text(model.provider == .qwenLive ? AppLocalization.string("Qwen gets what your Hermes agent remembers about you, from whichever memory Hermes is set up with, and can search it for more. That memory is sent to Alibaba Cloud with the conversation. Applies to the next conversation.", table: .voice) : AppLocalization.string("Gemini gets what your Hermes agent remembers about you, from whichever memory Hermes is set up with, and can search it for more. That memory is sent to Google with the conversation. Applies to the next conversation.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                if model.watchMemoryPending {
                    Text(AppLocalization.string("Turning off memory for a Watch call is pending sync.", table: .voice))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Use Hermes personality", isOn: Binding(
                    get: { personality },
                    set: { requested in
                        personality = requested
                        model.setPersonality(requested)
                    }
                ))
                Text(model.provider == .qwenLive ? AppLocalization.string("Qwen talks with the personality in this profile's SOUL.md, without reading out actions or emoji. SOUL.md is sent to Alibaba Cloud with the conversation. Applies to the next conversation.", table: .voice) : AppLocalization.string("Gemini talks with the personality in this profile's SOUL.md, without reading out actions or emoji. SOUL.md is sent to Google with the conversation. Applies to the next conversation.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Talk over it on the speaker", isOn: Binding(
                    get: { speakerBargeIn },
                    set: { requested in
                        speakerBargeIn = requested
                        model.setSpeakerBargeIn(requested)
                    }
                ))
                Text((model.provider == .qwenLive ? AppLocalization.string("Experimental. Keeps the microphone open while Qwen talks on the phone's speaker or in the car, with iOS echo cancellation, so you can cut in by speaking. Headphones and AirPods always allow this. Turn it off if Qwen keeps cutting itself off. Shared by Qwen Live, Gemini Live, Grok Live, Local Live and Classic voice. Applies to the next conversation.", table: .voice) : AppLocalization.string("Experimental. Keeps the microphone open while Gemini talks on the phone's speaker or in the car, with iOS echo cancellation, so you can cut in by speaking. Headphones and AirPods always allow this. Turn it off if Gemini keeps cutting itself off. Shared by Qwen Live, Gemini Live, Grok Live, Local Live and Classic voice. Applies to the next conversation.", table: .voice)) + " " + AppLocalization.string("Calls from Hermes don't use it, so their voice starts right away.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Save calls to Sessions", isOn: Binding(
                    get: { saveCalls },
                    set: { requested in
                        saveCalls = requested
                        model.setSaveCalls(requested)
                    }
                ))
                Text("Each call's transcript is saved to your Hermes server's history and shows under Voice in Sessions, where you can read it or resume the call. When a chat called you, or a call from a long chat ran in a side chat, the save also hands that chat what you said after its last request. Off: no transcript is saved and the chat gets no recap after you hang up, though requests and answers sent during the call still go through. Needs an up-to-date Hermes notifier plugin. Shared by every live voice mode. Applies to the next conversation.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task { if enabled { await check() } }
        // A profile switch can change the preference under a retained view.
        .onChange(of: model.enabled) { _, newValue in enabled = newValue }
        .onChange(of: model.search) { _, newValue in search = newValue }
        .onChange(of: model.voice) { _, newValue in voice = newValue ?? "" }
        .onChange(of: model.memory) { _, newValue in memory = newValue }
        .onChange(of: model.personality) { _, newValue in personality = newValue }
        .onChange(of: model.saveCalls) { _, newValue in saveCalls = newValue }
        .onChange(of: model.speakerBargeIn) { _, newValue in speakerBargeIn = newValue }
        .onChange(of: model.thinking) { _, newValue in thinking = newValue }
    }

    private func check() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        switch await model.checkAvailability() {
        case .success(let availability):
            let line: String?
            if case .available(let modelName) = availability {
                line = AppLocalization.string("Available (\(modelName))", table: .voice)
            } else {
                line = PluginUpdateAsk.reason(availability.userFacingReason(for: model.provider == .qwenLive ? .qwen : .gemini))
            }
            status = line
            isAvailable = availability.isAvailable
            if let line { model.keepStatus(LiveVoiceStatusLine(text: line, isAvailable: availability.isAvailable)) }
        case .failure(let error):
            isAvailable = false
            status = UserFacingError.message(for: error)
        }
    }
}

/// Gemini Live's sheet, which Grok Live and Local Live share: they run on
/// the same conversation controller.
struct GeminiLiveVoiceSheet: View {
    enum Engine {
        case gemini
        case qwen
        case grok
        case local

        var title: String {
            switch self {
            case .gemini: return "Gemini Live"
            case .qwen: return AppLocalization.string("Qwen Live")
            case .grok: return "Grok Live"
            case .local: return AppLocalization.string("Local Live")
            }
        }

        var callEngine: VoiceCallEngine {
            switch self {
            case .gemini: return .geminiLive
            case .qwen: return .qwenLive
            case .grok: return .grokLive
            case .local: return .localLive
            }
        }
    }

    @ObservedObject var controller: GeminiLiveConversationController
    let jobs: VoiceBackgroundJobSupervisor
    /// Passed to the call screen for its own sheets; not observed.
    let appState: AppState
    var engine: Engine = .gemini
    /// Resolved `video` capability for Local Live from `AppState`, observed by `RootView`.
    var localLiveVideoSupported = false
    /// Up before its call opens, for a widget's Talk or Siri waiting on
    /// Hermes (`AppState.waitingCall`).
    var waitsToStart = false
    let onClose: () -> Void
    let onRetry: () -> Void

    /// The screen shows its call connecting, without the last call's lines,
    /// until the call's own connecting state takes over.
    private var isWaiting: Bool { waitsToStart && !controller.isActive }

    var body: some View {
        LiveVoiceCallSheet(
            title: engine.title,
            phase: isWaiting ? .connecting : Self.callPhase(controller.phase, microphoneMuted: controller.isMicrophoneMuted),
            waitsToStart: isWaiting,
            statusText: isWaiting ? AppLocalization.string("Connecting…") : statusText,
            transcript: isWaiting ? [] : controller.transcript,
            assistantLabel: speakerLabel,
            jobs: jobs,
            appState: appState,
            isMicrophoneMuted: controller.isMicrophoneMuted,
            isSpeakerMuted: controller.isSpeakerMuted,
            canMute: controller.isActive && !controller.isEnding,
            canInterrupt: controller.phase == .speaking,
            onToggleMute: { controller.setMicrophoneMuted(!controller.isMicrophoneMuted) },
            onToggleSpeaker: { controller.setSpeakerMuted(!controller.isSpeakerMuted) },
            onInterrupt: { controller.interruptSpeaking() },
            // A call still waiting on Hermes has no chat to add a photo to,
            // and the Token Plan's qwen-audio takes voice only.
            showsCamera: !isWaiting && controller.takesPhotos,
            liveVideo: (!isWaiting && engine == .local && localLiveVideoSupported && controller.takesPhotos) ? appState.localLiveVideoController : nil,
            photoRequests: engine == .local ? appState.localLivePhotoRequests : nil,
            onEnd: onClose,
            onRetry: onRetry,
            // A call still waiting on Hermes has no mode to move yet; one on
            // another profile than the one on screen would save the mode
            // there and start again on it.
            modeSwitch: isWaiting || appState.callProfileOffScreen != nil ? nil : appState.voiceModeSwitch(for: engine.callEngine),
            consent: isWaiting ? nil : controller.awaitingConsent,
            onAllowConsent: {
                guard let mode = controller.awaitingConsent else { return }
                appState.setLiveVoiceConsent(true, for: mode)
                onRetry()
            },
            onDeclineConsent: {
                guard let mode = controller.awaitingConsent else {
                    onClose()
                    return
                }
                Task { @MainActor in
                    await appState.declineLiveVoiceConsent(for: mode)
                }
            }
        )
        .safeAreaInset(edge:.top, spacing:0) {
            if engine == .local && controller.isActive {
                LiveCanvasButton(canvas:appState.localLiveCanvas, call:controller, end:onClose, showMessage:appState.showLiveCanvasMessage)
            }
        }
        // The status and new turns change without focus moving.
        .onChange(of: controller.phase) { _, _ in
            // A consent stop shows the question, not the Watch's wording.
            let consentQuestion = controller.awaitingConsent.map { AppLocalization.string("Send your voice to \($0.company)?", table: .voice) }
            AccessibilityNotification.Announcement(consentQuestion ?? statusText).post()
        }
        // Said outright: the status only mentions the mute while listening.
        .onChange(of: controller.isMicrophoneMuted) { _, muted in
            // A new call clearing the last one's mute isn't the user's doing.
            guard controller.isActive, controller.phase != .connecting else { return }
            AccessibilityNotification.Announcement(muted
                ? AppLocalization.string("Microphone muted", table: .voice)
                : AppLocalization.string("Microphone unmuted", table: .voice)).post()
        }
        .onChange(of: controller.isSpeakerMuted) { _, muted in
            guard controller.isActive, controller.phase != .connecting else { return }
            AccessibilityNotification.Announcement(muted
                ? AppLocalization.string("Assistant silenced", table: .voice)
                : AppLocalization.string("Assistant's sound back on", table: .voice)).post()
        }
        // Each line once, with its final text (not the first fragment).
        .onChange(of: controller.finishedTurn) { _, turn in
            guard let turn else { return }
            AccessibilityNotification.Announcement(turn.speaker == .user
                ? AppLocalization.string("You: \(turn.text)")
                : speakerLabel(turn.text)).post()
        }
    }

    static func callPhase(_ phase: GeminiLiveConversationController.Phase, microphoneMuted: Bool) -> LiveVoiceCallPhase {
        switch phase {
        case .idle: return .idle
        case .connecting, .reconnecting: return .connecting
        case .listening: return microphoneMuted ? .muted : .listening
        case .speaking: return .speaking
        case .paused: return .muted
        case .ending: return .ending
        case .failed: return .failed
        }
    }

    private func speakerLabel(_ text: String) -> String {
        switch engine {
        case .gemini: return AppLocalization.string("Gemini: \(text)", table: .voice)
        case .qwen: return AppLocalization.string("Qwen: \(text)", table: .voice)
        case .grok: return AppLocalization.string("Grok: \(text)", table: .voice)
        // Hermes writes a Local Live call's replies; the server only speaks them.
        case .local: return AppLocalization.string("Hermes: \(text)")
        }
    }

    private var statusText: String {
        Self.statusText(for: controller.phase, engine: engine, microphoneMuted: controller.isMicrophoneMuted,
                        speakerMuted: controller.isSpeakerMuted)
    }

    /// Canvas shares the call's captions but leaves long diagnostics on the call screen.
    static func statusText(for phase: GeminiLiveConversationController.Phase, engine: Engine,
                           microphoneMuted: Bool, speakerMuted: Bool, compact: Bool = false) -> String {
        switch phase {
        case .idle: return AppLocalization.string("Not connected")
        case .connecting:
            if compact { return AppLocalization.string("Connecting…") }
            switch engine {
            case .gemini: return AppLocalization.string("Connecting to Gemini Live…", table: .voice)
            case .qwen: return AppLocalization.string("Connecting to Qwen Live…", table: .voice)
            case .grok: return AppLocalization.string("Connecting to Grok Live…", table: .voice)
            case .local: return AppLocalization.string("Connecting to your speech server…", table: .voice)
            }
        case .reconnecting: return AppLocalization.string("Reconnecting…")
        case .listening: return microphoneMuted ? AppLocalization.string("Microphone muted", table: .voice) : AppLocalization.string("Listening")
        case .speaking: return speakerMuted ? AppLocalization.string("Speaking, silenced", table: .voice) : AppLocalization.string("Speaking")
        case .paused: return compact ? AppLocalization.string("Paused") : AppLocalization.string("Paused while another sound plays", table: .voice)
        case .ending: return AppLocalization.string("Ending conversation…", table: .voice)
        case .failed(let message): return compact ? AppLocalization.string("Failed") : message
        }
    }
}

/// Under an attached call's status, the first few times: the call works in
/// its chat, and "quick…" runs a fast job instead.
struct LiveVoiceQuickHint: View {
    static let shownCountKey = "conduit.liveVoiceQuickHintShown"
    static let timesShown = 3

    /// Observed here, not by the sheet: job progress shouldn't redraw the
    /// whole call.
    @ObservedObject var jobs: VoiceBackgroundJobSupervisor
    @AppStorage(LiveVoiceQuickHint.shownCountKey) private var shownCount = 0
    @State private var isShown = false
    /// Chats already counted while the app runs: bringing a minimised call
    /// back, or calling the same chat again, doesn't count twice.
    @MainActor private static var countedThisRun: Set<String> = []

    private var thread: String? { jobs.liveThread?.title }
    /// The chat's durable id: a resumed chat runs under a new runtime id.
    private var threadID: String? { jobs.liveThread.map { $0.storedSessionID ?? $0.runtimeSessionID } }

    var body: some View {
        // Held, so the checks below run while it's hidden: they show it.
        ModifierHost {
            if isShown, let thread {
                Text(AppLocalization.string("Working in \(thread). Say “quick…” for a fast side job.", table: .voice))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
        .onAppear { showIfDue() }
        .onChange(of: threadID) { _, _ in showIfDue() }
    }

    private func showIfDue() {
        guard let threadID, thread != nil else {
            isShown = false
            return
        }
        isShown = Self.shows(threadID: threadID, shownCount: &shownCount, counted: &Self.countedThisRun)
    }

    /// Counted once per chat; one already counted shows it again.
    static func shows(threadID: String, shownCount: inout Int, counted: inout Set<String>) -> Bool {
        if counted.contains(threadID) { return true }
        guard shownCount < timesShown else { return false }
        shownCount += 1
        counted.insert(threadID)
        return true
    }
}

/// What Voice settings needs for the voice-job model choice.
struct VoiceJobModelSettingsModel {
    var provider: String?
    var model: String?
    var reasoningEffort: String?
    /// The models as last read, kept on the phone, for the menu to open on
    /// (#1533).
    var keptProviders: () -> [ProviderInfo] = { [] }
    /// Nil when Hermes didn't answer: the menu keeps the models it lists.
    var loadProviders: () async -> [ProviderInfo]?
    var save: (_ provider: String?, _ model: String?, _ reasoningEffort: String?) -> Void
}

/// The model and reasoning level for Hermes sessions that voice background
/// jobs create (both Voice modes). A faster model here keeps spoken
/// requests quick without changing the profile's main chat model.
struct VoiceJobModelSettingsSection: View {
    let settings: VoiceJobModelSettingsModel
    @State private var selection: String
    @State private var reasoning: String
    @State private var providers: [ProviderInfo] = []
    @State private var providersFailed = false
    /// Hermes answered the models read: only then is a model picked, as a
    /// list that didn't load is never picked from.
    @State private var modelsAnswered = false
    /// Counts the models reads, so only the last one asked lands.
    @State private var providersRead = 0

    private static let profileDefault = ""

    init(settings: VoiceJobModelSettingsModel) {
        self.settings = settings
        _selection = State(initialValue: settings.model.map { Self.tag(provider: settings.provider, model: $0) } ?? Self.profileDefault)
        _reasoning = State(initialValue: settings.reasoningEffort ?? Self.profileDefault)
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Voice jobs", table: .voice), symbol: "bolt.horizontal.circle", tint: .conduitAccent) {
            TaggedModelChooserLink(
                pageTitle: AppLocalization.string("Voice jobs", table: .voice),
                defaultTitle: AppLocalization.string("Profile default"),
                choice: TaggedModelChoice(defaultTag: Self.profileDefault, selection: selection),
                catalog: ModelChooserCatalog(providers: providers, loaded: !providers.isEmpty || modelsAnswered, answered: modelsAnswered, failed: providersFailed),
                disabled: !modelsAnswered,
                retry: { Task { await loadProviders() } },
                onSelect: { selection = $0 },
                reasoning: ModelChooserReasoning(
                    effort: reasoning,
                    inheritTitle: AppLocalization.string("Profile default"),
                    levels: Self.chooserLevels,
                    set: { reasoning = $0 }
                ),
                reasoningTitle: reasoning == Self.profileDefault ? nil : ReasoningEffortLevel.displayTitle(for: reasoning),
                identifier: "settings.voiceJobs.model"
            )
            if providersFailed {
                // The models listed stay up; Hermes didn't answer.
                ModelCatalogPlaceholder(state: .failed) { Task { await loadProviders() } }
            }
            Text("The model Hermes uses for background jobs started by voice. A fast model with low reasoning keeps spoken requests quick; your chats keep the profile's model.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear { if providers.isEmpty { providers = settings.keptProviders() } }
        .task {
            await loadProviders()
            // Hermes fetches a stale provider list in the background
            // meanwhile (issue 1807).
            await ModelCatalogSettle.readAgain { await loadProviders() }
        }
        .onChange(of: selection) { _, _ in save() }
        .onChange(of: reasoning) { _, _ in save() }
    }

    private func loadProviders() async {
        providersRead += 1
        let asked = providersRead
        let loaded = await settings.loadProviders()
        // A read asked since (the read again, Try Again) has the newer answer.
        guard asked == providersRead else { return }
        if let loaded {
            providers = loaded
            modelsAnswered = true
        }
        providersFailed = loaded == nil
    }

    private func save() {
        let chosen = selection == Self.profileDefault ? nil : Self.parse(selection)
        settings.save(chosen?.provider, chosen?.model, reasoning == Self.profileDefault ? nil : reasoning)
    }

    /// The reasoning levels Hermes takes for a voice job and a helper
    /// model: every level the Model sheet offers but Ultra.
    static let chooserLevels: [ReasoningEffortLevel] = [.off, .minimal, .low, .medium, .high, .xhigh, .max]

    /// A provider pinned without a model: Hermes runs its default model.
    static func providerDefaultTitle(_ provider: String) -> String {
        AppLocalization.string("Default") + " · " + provider
    }

    /// Picker tag for a provider/model pair (provider may be empty).
    static func tag(provider: String?, model: String) -> String {
        "\(provider ?? "")\u{1F}\(model)"
    }

    static func parse(_ tag: String) -> (provider: String?, model: String) {
        let parts = tag.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return (nil, tag) }
        return (parts[0].isEmpty ? nil : String(parts[0]), String(parts[1]))
    }
}

/// A model setting saved as a picker tag (`provider\u{1F}model`, see
/// VoiceJobModelSettingsSection.tag), with a default choice of its own: the
/// voice job and voice reply models, the Helper models and Pulse's model.
struct TaggedModelChoice {
    let defaultTag: String
    let selection: String

    var isDefault: Bool { selection == defaultTag }

    /// The setting's pick, nil on its default.
    var pick: ModelChooserPick? {
        guard !isDefault else { return nil }
        let held = VoiceJobModelSettingsSection.parse(selection)
        return ModelChooserPick(provider: held.provider ?? "", model: held.model)
    }

    /// The listed provider holding the pick. A pick saved under another of
    /// its provider's spellings (an alias, `custom:<key>`) is that
    /// provider's row; one row only: the provider named exactly, else the
    /// first whose other spellings match, among those listing the model.
    func heldProvider(in providers: [ProviderInfo]) -> String? {
        let held = VoiceJobModelSettingsSection.parse(selection)
        guard !isDefault, !held.model.isEmpty, let wanted = held.provider else { return nil }
        let listing = providers.filter { $0.models.contains { $0.id == held.model } }
        return (listing.first { $0.name == wanted } ?? listing.first { $0.matches(wanted) })?.name
    }

    func isPicked(_ provider: ProviderInfo, _ model: ModelInfo, in providers: [ProviderInfo]) -> Bool {
        heldProvider(in: providers) == provider.name && model.id == VoiceJobModelSettingsSection.parse(selection).model
    }

    /// The tag a listed row saves: the pick's own spelling for its row, so
    /// re-picking it writes nothing.
    func tag(for provider: ProviderInfo, _ model: ModelInfo, in providers: [ProviderInfo]) -> String {
        isPicked(provider, model, in: providers) ? selection : VoiceJobModelSettingsSection.tag(provider: provider.name, model: model.id)
    }

    /// The Settings row's lines: the default's title, the listed row, or a
    /// held pick as saved ("model · provider", or "Default · provider" for
    /// a provider pinned without a model).
    func lines(
        in providers: [ProviderInfo],
        defaultTitle: String,
        reasoning: String? = nil,
        hiding visibility: ModelVisibility = ModelVisibility()
    ) -> (value: String, detail: String?) {
        guard let pick else { return (defaultTitle, reasoning) }
        if pick.model.isEmpty {
            // Named as its row names it, as the Model page's top card does.
            let title = providers.row(named: pick.provider)?.title ?? pick.provider
            return (VoiceJobModelSettingsSection.providerDefaultTitle(title), reasoning)
        }
        let provider = heldProvider(in: providers).flatMap { name in providers.first { $0.name == name } }
        let model = provider?.models.first { $0.id == pick.model }
        let providerTitle = provider?.title ?? (pick.provider.isEmpty ? nil : pick.provider)
        let detail = [providerTitle, reasoning].compactMap { $0 }.joined(separator: " · ")
        return (model.flatMap { provider?.title(for: $0, hiding: visibility) } ?? pick.model, detail.isEmpty ? nil : detail)
    }
}

/// A tagged model setting's row, opening its Model page.
struct TaggedModelChooserLink: View {
    @EnvironmentObject private var appState: AppState
    var rowTitle = AppLocalization.string("Model")
    var pageTitle = AppLocalization.string("Model")
    let defaultTitle: String
    var defaultDetail: String? = nil
    let choice: TaggedModelChoice
    let catalog: ModelChooserCatalog
    var disabled = false
    let retry: () -> Void
    let onSelect: (String) -> Void
    var reasoning: ModelChooserReasoning? = nil
    /// The reasoning's name on the row, where the setting has one.
    var reasoningTitle: String? = nil
    var footer: AnyView? = nil
    var identifier: String? = nil
    /// The page's Refresh models: off for another profile's models.
    var offersRefresh = true

    var body: some View {
        NavigationLink {
            ModelChooserPage(
                title: pageTitle,
                catalog: catalog,
                retry: retry,
                offersRefresh: offersRefresh,
                defaultChoice: ModelChooserDefault(title: defaultTitle, detail: defaultDetail),
                pick: choice.pick,
                isPicked: { choice.isPicked($0, $1, in: catalog.providers) },
                reasoning: reasoning,
                disabled: disabled,
                onDefault: { onSelect(choice.defaultTag) },
                onPick: { onSelect(choice.tag(for: $0, $1, in: catalog.providers)) },
                footer: footer
            )
        } label: {
            let lines = choice.lines(in: catalog.providers, defaultTitle: defaultTitle, reasoning: reasoningTitle, hiding: appState.modelVisibility)
            ModelChooserLinkRow(title: rowTitle, value: lines.value, detail: lines.detail)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier ?? "modelChooser.link")
    }
}

/// One of Hermes' helper model slots (`auxiliary.<task>`), read from
/// `/api/model/auxiliary`: spoken classic-voice turns (`voice_chat`) and
/// the helper models on Models & providers.
struct VoiceReplyModelSetting: Equatable {
    static let task = "voice_chat"

    /// The slot: `voice_chat` for voice replies.
    var task: String = Self.task
    /// `auto` with an empty model follows the chat's model.
    var provider: String
    var model: String
    /// Nil follows the chat's reasoning; `none` (Hermes' default) is off.
    var reasoningEffort: String?
    /// An endpoint of the slot's own (`auxiliary.<task>.base_url`), such as
    /// a local server. Hermes keeps it while the provider stays, so a save
    /// never sends it.
    var baseURL: String?

    /// Nil when this Hermes has no such slot.
    init?(auxiliaryResponse response: [String: Any], task: String = Self.task) {
        let tasks = response["tasks"] as? [[String: Any]] ?? []
        guard let row = tasks.first(where: { $0["task"] as? String == task }) else { return nil }
        self.init(row: row)
    }

    /// A row of `/api/model/auxiliary`'s tasks; nil without a task name.
    init?(row: [String: Any]) {
        let task = (row["task"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        guard !task.isEmpty else { return nil }
        self.task = task
        let provider = (row["provider"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        self.provider = provider.isEmpty ? "auto" : provider
        model = (row["model"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let effort = (row["reasoning_effort"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        reasoningEffort = effort.isEmpty ? nil : effort
        let url = (row["base_url"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        baseURL = url.isEmpty ? nil : url
    }

    init(task: String = Self.task, provider: String, model: String, reasoningEffort: String?, baseURL: String? = nil) {
        self.task = task
        self.provider = provider
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.baseURL = baseURL
    }

    /// Follows the chat's model.
    var followsChats: Bool { model.isEmpty && !providerOnly }

    /// A provider pinned without a model: Hermes runs that provider's
    /// default model, not the chat's.
    var providerOnly: Bool {
        model.isEmpty && !provider.isEmpty && provider != "auto"
    }

    /// The slot's own endpoint by host (and port), never its path or any
    /// credentials in it.
    var endpointHost: String? {
        guard let baseURL else { return nil }
        guard let components = URLComponents(string: baseURL), let host = components.host, !host.isEmpty else {
            return nil
        }
        return components.port.map { "\(host):\($0)" } ?? host
    }

    /// `POST /api/model/set` body. An explicit null reasoning means "same as
    /// chats"; Hermes keeps it from falling back to its off default.
    /// `confirmed` answers Hermes' price check for a model the user chose
    /// anyway.
    func assignmentBody(profile: String, confirmed: Bool = false) -> [String: Any] {
        var body: [String: Any] = [
            "scope": "auxiliary",
            "task": task,
            "provider": provider.isEmpty ? "auto" : provider,
            "model": model,
            "reasoning_effort": reasoningEffort ?? NSNull(),
            "profile": profile
        ]
        if confirmed { body["confirm_expensive_model"] = true }
        return body
    }
}

/// How a helper model save ended.
enum HelperModelSaveResult: Equatable {
    case saved
    /// Hermes didn't take it, saying why.
    case refused(String)
    /// Hermes' price check asks before it takes the model: its warning,
    /// for the user to choose it anyway.
    case needsConfirmation(String)
}

/// What Voice settings needs for the voice reply model choice.
struct VoiceReplyModelSettingsModel {
    /// The setting and models as Hermes gave them last, kept on the phone:
    /// the section opens on them (#1533).
    var kept: () -> VoiceReplyModelSetting? = { nil }
    var keptProviders: () -> [ProviderInfo] = { [] }
    /// Nil when this Hermes has no voice reply slot; throws when Hermes
    /// didn't answer.
    var load: () async throws -> VoiceReplyModelSetting?
    var loadProviders: () async -> [ProviderInfo]?
    /// Writes the setting; `confirmed` answers Hermes' price check.
    var save: (VoiceReplyModelSetting, _ confirmed: Bool) async -> HelperModelSaveResult
    /// The Model page's Refresh models: off for another profile's slot,
    /// as the refresh asks the open profile's Hermes.
    var offersRefresh = true
}

/// The Voice replies section's setting and picks, apart from its view so
/// the order of Hermes' answers and the writes can be tested (#1533).
struct VoiceReplyModelPicks {
    static let sameAsChats = ""
    static let inheritReasoning = "inherit"

    /// What Hermes holds, as it last answered or took a write. Nil hides
    /// the section, for a Hermes without the slot.
    private(set) var saved: VoiceReplyModelSetting?
    var selection = Self.sameAsChats
    var reasoning = "none"
    /// Hermes answered. Until then the section shows the setting kept on
    /// the phone, and its pickers wait: a save writes the whole setting,
    /// which may be stale.
    private(set) var answered = false
    private(set) var readFailed = false
    /// A pick is being written: the pickers wait for it.
    private(set) var writing = false
    /// Why Hermes didn't take the last pick, shown under the pickers.
    private(set) var refusal: String?
    /// The pick Hermes' price check asked about, for Use It Anyway.
    private(set) var confirmable: VoiceReplyModelSetting?
    /// Counts the writes: an answer to a read asked before one, or while
    /// one was out, may predate it.
    private var writes = 0
    /// Counts the reads, and names the newest one Hermes answered: an
    /// answer to a read asked before it is older than what's shown.
    private var reads = 0
    private var newestAnsweredRead = 0

    /// A read, as it was asked.
    struct Read {
        fileprivate let number: Int
        fileprivate let writes: Int
        fileprivate let duringWrite: Bool
    }

    mutating func readAsked() -> Read {
        reads += 1
        return Read(number: reads, writes: writes, duringWrite: writing)
    }

    /// Nothing from Hermes is shown yet: the kept setting can be.
    var opensOnKept: Bool { saved == nil && !answered }

    /// What the section shows.
    enum Shown: Equatable {
        case hidden, loading, failed, noSlot, setting
    }

    /// Voice settings shows the section only with a setting: hidden
    /// meanwhile, and on a Hermes without the slot. A helper's page is
    /// nothing else, so it says it's waiting, that the read failed, or
    /// that Hermes no longer has the slot.
    func shown(onHelperPage: Bool) -> Shown {
        if saved != nil { return .setting }
        guard onHelperPage else { return .hidden }
        if answered { return .noSlot }
        return readFailed ? .failed : .loading
    }

    /// The setting Hermes gave last, kept on the phone, drawn before the
    /// first frame while Hermes is asked again.
    mutating func showKept(_ setting: VoiceReplyModelSetting?) {
        guard opensOnKept else { return }
        show(setting)
    }

    /// Hermes' answer to `read`, shown unless a pick's write was out when
    /// it was asked or went out since, as the pick stays then, or a read
    /// asked after it answered first. False for the last: the models read
    /// with it are older than the ones shown too.
    @discardableResult
    mutating func hermesAnswered(_ setting: VoiceReplyModelSetting?, to read: Read) -> Bool {
        guard read.number > newestAnsweredRead else { return false }
        newestAnsweredRead = read.number
        readFailed = false
        if !read.duringWrite, read.writes == writes { show(setting) }
        answered = true
        return true
    }

    /// A read that fails keeps what's shown. One asked before the newest
    /// answer is older than what's shown, and says nothing.
    mutating func readDidFail(_ read: Read) {
        guard read.number > newestAnsweredRead else { return }
        readFailed = true
    }

    /// The setting the picks ask Hermes for, nil when they change nothing:
    /// showing Hermes' setting changes the pickers too. One write is out at
    /// a time, and only once Hermes answered.
    mutating func writeAsked() -> VoiceReplyModelSetting? {
        guard answered, !writing, let saved, chosen != saved else { return nil }
        writing = true
        writes += 1
        refusal = nil
        confirmable = nil
        return chosen
    }

    /// The pick Hermes' price check asked about, written again with the
    /// user's yes; nil when there's none or a write is out.
    mutating func confirmAsked() -> VoiceReplyModelSetting? {
        guard !writing, let confirmable else { return nil }
        writing = true
        writes += 1
        refusal = nil
        self.confirmable = nil
        // Shown while it's written; a refusal puts back what Hermes holds.
        selection = Self.selection(for: confirmable)
        reasoning = confirmable.reasoningEffort ?? Self.inheritReasoning
        return confirmable
    }

    private static func selection(for setting: VoiceReplyModelSetting) -> String {
        setting.followsChats ? sameAsChats : VoiceJobModelSettingsSection.tag(provider: setting.provider, model: setting.model)
    }

    /// The model Hermes runs the slot on, its endpoint's host beside it.
    var endpointCaption: String? {
        saved?.endpointHost.map { AppLocalization.string("Runs on your endpoint at \($0). A model from another provider moves it off.", table: .voice) }
    }

    /// How a write ended: Hermes took it, refused it, or asks first.
    mutating func writeEnded(_ setting: VoiceReplyModelSetting, result: HelperModelSaveResult) {
        switch result {
        case .saved:
            writeEnded(setting, refusal: nil)
        case .refused(let reason):
            writeEnded(setting, refusal: reason)
        case .needsConfirmation(let warning):
            writeEnded(setting, refusal: warning)
            confirmable = setting
        }
    }

    /// Hermes took `setting`, or refused it, saying why: the pickers then
    /// show what Hermes holds again.
    mutating func writeEnded(_ setting: VoiceReplyModelSetting, refusal: String?) {
        writing = false
        guard let refusal else {
            saved = setting
            return
        }
        self.refusal = refusal
        show(saved)
    }

    private var chosen: VoiceReplyModelSetting {
        let pick = selection == Self.sameAsChats ? nil : VoiceJobModelSettingsSection.parse(selection)
        // "Same as chats" unpins the provider too; a provider pinned
        // without a model is a choice of its own.
        let provider = pick.map { $0.provider ?? "auto" } ?? "auto"
        return VoiceReplyModelSetting(
            task: saved?.task ?? VoiceReplyModelSetting.task,
            provider: provider,
            model: pick?.model ?? "",
            reasoningEffort: reasoning == Self.inheritReasoning ? nil : reasoning,
            // The slot's endpoint stays while its provider does, as Hermes
            // keeps it then.
            baseURL: provider == saved?.provider ? saved?.baseURL : nil
        )
    }

    /// Shows `setting`, or hides the section. The saved value goes with the
    /// pickers', so these changes write nothing.
    private mutating func show(_ setting: VoiceReplyModelSetting?) {
        saved = setting
        guard let setting else { return }
        selection = Self.selection(for: setting)
        reasoning = setting.reasoningEffort ?? Self.inheritReasoning
    }
}

/// The model and reasoning Hermes answers classic-voice turns with, or
/// (on a helper model's page) runs one of its helper jobs with. Hidden on
/// a Hermes without the slot.
struct VoiceReplyModelSettingsSection: View {
    let settings: VoiceReplyModelSettingsModel
    /// The page is asking Hermes again (Check again too).
    var pageIsChecking = false
    /// A helper model's own heading and words; nil for Voice replies.
    var helper: HelperModelSlot?
    /// The coordination helper's: its own words, and the models that suit it.
    var job: HelperModelJob?
    @State private var picks = VoiceReplyModelPicks()
    @State private var providers: [ProviderInfo] = []
    @State private var providersFailed = false
    /// Hermes answered the models read: only then is a model picked.
    @State private var modelsAnswered = false
    /// Counts the models reads, so only the last one asked lands.
    @State private var providersRead = 0

    var body: some View {
        // Held, so the reads below run while nothing is shown yet.
        ModifierHost {
            let shown = picks.shown(onHelperPage: helper != nil)
            if shown != .hidden {
                ConduitSettingsSection(
                    title: job?.title ?? helper?.title ?? AppLocalization.string("Voice replies"),
                    symbol: helper?.symbol ?? "waveform.circle",
                    tint: .conduitAura
                ) {
                    SettingsScopeLine(.profile)
                    switch shown {
                    case .setting, .hidden:
                        pickers
                    case .loading:
                        ProgressView().frame(maxWidth: .infinity).accessibilityLabel(AppLocalization.string("Loading…"))
                    case .failed:
                        ModelCatalogPlaceholder(state: .failed) { Task { await tryAgain() } }
                    case .noSlot:
                        Text(AppLocalization.string("This Hermes no longer has this helper model.", table: .voice))
                            .scaledFont(.subheadline).foregroundStyle(.secondary)
                    }
                    if let helper {
                        Text(verbatim: job?.caption ?? helper.caption)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("The model Hermes answers you with in a voice conversation. Reasoning is off by default so replies start sooner; typed messages keep the chat's model. Hermes Desktop uses this setting too.")
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear(perform: showKept)
        .task {
            await read()
            // Hermes fetches a stale provider list in the background
            // meanwhile (issue 1807); a setting read that failed waits for
            // the page's next check, as before.
            await ModelCatalogSettle.readAgain {
                guard !picks.readFailed else { return }
                await reloadProviders()
            }
        }
        // After a read that failed, the page's next check (its Check again
        // too) asks Hermes again.
        .onChange(of: pageIsChecking) { _, checking in
            guard !checking, picks.readFailed else { return }
            Task { await read() }
        }
        .onChange(of: picks.selection) { _, _ in save() }
        .onChange(of: picks.reasoning) { _, _ in save() }
    }

    @ViewBuilder private var pickers: some View {
        let followTitle = helper?.followTitle ?? AppLocalization.string("Same as chats")
        let inherits = picks.reasoning == VoiceReplyModelPicks.inheritReasoning
        TaggedModelChooserLink(
            pageTitle: job?.title ?? helper?.title ?? AppLocalization.string("Voice replies"),
            defaultTitle: followTitle,
            choice: TaggedModelChoice(defaultTag: VoiceReplyModelPicks.sameAsChats, selection: picks.selection),
            catalog: ModelChooserCatalog(providers: providers, loaded: !providers.isEmpty || modelsAnswered, answered: modelsAnswered, failed: providersFailed || picks.readFailed),
            disabled: pickersWait || !modelsAnswered,
            retry: { Task { await tryAgain() } },
            onSelect: { picks.selection = $0 },
            reasoning: ModelChooserReasoning(
                effort: inherits ? "" : picks.reasoning,
                inheritTitle: AppLocalization.string("Same as chats"),
                levels: VoiceJobModelSettingsSection.chooserLevels,
                disabled: pickersWait,
                set: { picks.reasoning = $0.isEmpty ? VoiceReplyModelPicks.inheritReasoning : $0 }
            ),
            reasoningTitle: inherits ? nil : ReasoningEffortLevel.displayTitle(for: picks.reasoning),
            footer: AnyView(warnings),
            identifier: helper.map { "settings.helperModel.\($0.id)" } ?? "settings.voiceReplies.model",
            offersRefresh: settings.offersRefresh
        )
        if providersFailed || picks.readFailed {
            // What's listed stays up; Hermes didn't answer.
            ModelCatalogPlaceholder(state: .failed) { Task { await tryAgain() } }
        }
        warnings
        if let job {
            HelperModelSuggestions(
                providers: providers, use: job.use,
                choice: TaggedModelChoice(defaultTag: VoiceReplyModelPicks.sameAsChats, selection: picks.selection),
                disabled: pickersWait || !modelsAnswered,
                onSelect: { picks.selection = $0 }
            )
        }
    }

    /// Hermes' refusal, Use It Anyway and the endpoint, under the row and
    /// on its Model page, where the pick that brought them is made.
    @ViewBuilder private var warnings: some View {
        if let refusal = picks.refusal {
            Text(verbatim: refusal)
                .scaledFont(.caption)
                .foregroundStyle(picks.confirmable == nil ? .red : .orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if picks.confirmable != nil {
            // Hermes' price check asked first: the user can
            // choose the model anyway.
            Button(AppLocalization.string("Use It Anyway")) { confirm() }
                .scaledFont(.subheadline.weight(.semibold))
                .tint(.conduitAccent)
                .disabled(picks.writing)
        }
        if let endpoint = picks.endpointCaption {
            Text(verbatim: endpoint)
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The pickers wait for Hermes' answer and for a save; Try Again
    /// doesn't, as it's how a failed read asks again.
    private var pickersWait: Bool { !picks.answered || picks.writing }

    /// A read that fails keeps what's shown, and the pickers wait.
    private func read() async {
        let asked = picks.readAsked()
        let setting: VoiceReplyModelSetting?
        do {
            setting = try await settings.load()
        } catch {
            picks.readDidFail(asked)
            return
        }
        var loaded: [ProviderInfo]?
        providersRead += 1
        let modelsAsked = providersRead
        if setting != nil { loaded = await settings.loadProviders() }
        guard picks.hermesAnswered(setting, to: asked) else { return }
        // A models read asked since has the newer list.
        guard modelsAsked == providersRead else { return }
        if let loaded {
            providers = loaded
            modelsAnswered = true
        }
        providersFailed = setting != nil && loaded == nil
    }

    /// Asks again for what didn't come: the setting with its models, or
    /// the models alone.
    private func tryAgain() async {
        if picks.readFailed {
            await read()
        } else {
            await reloadProviders()
        }
    }

    /// A read that fails keeps the models listed, saying so.
    private func reloadProviders() async {
        providersRead += 1
        let asked = providersRead
        let loaded = await settings.loadProviders()
        // A read asked since (the read again, Try Again) has the newer answer.
        guard asked == providersRead else { return }
        guard let loaded else {
            providersFailed = true
            return
        }
        providers = loaded
        modelsAnswered = true
        providersFailed = false
    }

    private func showKept() {
        guard picks.opensOnKept else { return }
        providers = settings.keptProviders()
        picks.showKept(settings.kept())
    }


    private func save() {
        guard let next = picks.writeAsked() else { return }
        Task {
            let result = await settings.save(next, false)
            picks.writeEnded(next, result: result)
        }
    }

    private func confirm() {
        guard let next = picks.confirmAsked() else { return }
        Task {
            let result = await settings.save(next, true)
            picks.writeEnded(next, result: result)
        }
    }
}
