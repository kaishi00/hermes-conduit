//
//  GPTLiveViews.swift
//  Conduit
//
//  GPT-Live voice mode: its Voice settings section and its sheet.
//

import SwiftUI

/// What Voice settings needs to show the GPT-Live option.
struct GPTLiveSettingsModel {
    var enabled: Bool
    var setEnabled: (Bool) -> Void
    /// Asks the Hermes host whether it can start GPT-Live on a billing.
    var checkAvailability: (GPTLiveBilling) async -> Result<GPTLiveAvailability, Error>
    /// Voice name; nil is the voice set on the Hermes server.
    var voice: String? = nil
    var setVoice: (String?) -> Void = { _ in }
    var memory: Bool = false
    var setMemory: (Bool) -> Void = { _ in }
    var watchMemoryPending: Bool = false
    var personality: Bool = false
    var setPersonality: (Bool) -> Void = { _ in }
    /// Save calls to the Hermes host's session history (Sessions > Voice).
    var saveCalls: Bool = true
    var setSaveCalls: (Bool) -> Void = { _ in }
    /// Who pays for calls (#559). Settings asks before choosing the API key
    /// or Nous credits.
    var billing: GPTLiveBilling = .subscription
    var setBilling: (GPTLiveBilling) -> Void = { _ in }
    /// The API key's voice; nil is the voice set on the Hermes server.
    var apiVoice: String? = nil
    var setAPIVoice: (String?) -> Void = { _ in }
    /// The voice on Nous credits; nil is the voice set on the Hermes server.
    var nousVoice: String? = nil
    var setNousVoice: (String?) -> Void = { _ in }
    /// Minutes an API-key or Nous-credits call may run; 0 is no limit.
    var apiMaxMinutes: Int = GPTLiveAPICallLimit.defaultMinutes
    var setAPIMaxMinutes: (Int) -> Void = { _ in }
    /// Whether calls Hermes places may run on the API key.
    var apiHermesCalls: Bool = false
    var setAPIHermesCalls: (Bool) -> Void = { _ in }
    /// Whether calls Hermes places may run on Nous credits.
    var nousHermesCalls: Bool = false
    var setNousHermesCalls: (Bool) -> Void = { _ in }
    /// The status line as its last check of this billing said, kept on the
    /// phone (#1533).
    var keptStatus: LiveVoiceStatusLine? = nil
    /// Keeps a check's line under the billing it checked.
    var keepStatus: (LiveVoiceStatusLine, GPTLiveBilling) -> Void = { _, _ in }
}

/// GPT-Live's voice on one billing: OpenAI's voices, and Custom voice…, which
/// opens a field for the ID of a voice made in the user's own OpenAI account
/// (desktop issue 2301).
struct GPTLiveVoicePicker: View {
    /// The voice in use; empty is the host's.
    let voice: String
    let choices: [(id: String, title: String)]
    let onSelect: (String) -> Void
    /// Custom voice… was picked and no ID is saved yet.
    @State private var asksForID = false
    @State private var draft: String
    @FocusState private var typing: Bool

    /// The picker's own tag; no voice is called that.
    private static let customID = "custom"

    init(voice: String, choices: [(id: String, title: String)], onSelect: @escaping (String) -> Void) {
        self.voice = voice
        self.choices = choices
        self.onSelect = onSelect
        _draft = State(initialValue: GPTLiveVoice.isCustom(voice) ? voice : "")
    }

    private var isCustom: Bool { asksForID || GPTLiveVoice.isCustom(voice) }
    private var typed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ConduitMenuPicker(
            value: isCustom ? Self.customID : voice,
            choices: choices + [(id: Self.customID, title: AppLocalization.string("Custom voice…", table: .voice))],
            onSelect: { chosen in
                guard chosen != Self.customID else {
                    asksForID = true
                    return
                }
                asksForID = false
                draft = ""
                onSelect(chosen)
            }
        ) {
            Text("Voice").foregroundStyle(.secondary)
        }
        if isCustom {
            LabeledContent {
                TextField(AppLocalization.string("Voice ID", table: .voice), text: $draft, prompt: Text(verbatim: "voice_…"))
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($typing)
                    .onSubmit(save)
                    .accessibilityIdentifier("voice.gpt.custom-voice")
            } label: {
                Text(AppLocalization.string("Voice ID", table: .voice)).foregroundStyle(.secondary)
            }
            .onAppear {
                if GPTLiveVoice.isCustom(voice) { draft = voice } else { typing = true }
            }
            .onChange(of: typing) { _, now in if !now { save() } }
            .onChange(of: voice) { old, now in
                guard GPTLiveVoice.isCustom(now) else { return }
                asksForID = false
                // What's being typed stays; an ID nobody edited follows the
                // voice, so leaving the field can't put the old one back.
                if !typing || typed == old { draft = now }
            }
            // Leaving Settings with the keyboard still up keeps what was typed.
            .onDisappear(perform: save)
            Text(AppLocalization.string("The ID of a voice you made in your OpenAI account, which starts with voice_. Your ChatGPT plan may not offer it: use the API key then. Needs the latest Conduit plugin on your Hermes server.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(!typing && !typed.isEmpty && !GPTLiveVoice.isCustom(typed) ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
    }

    /// Saves a whole ID; anything else stays in the field, its caption in
    /// orange, and the voice in use stays as it was.
    private func save() {
        guard isCustom, GPTLiveVoice.isCustom(typed), typed != voice else { return }
        onSelect(typed)
    }
}

struct GPTLiveSettingsSection: View {
    let model: GPTLiveSettingsModel
    /// Off when Voice settings picks the mode with its own picker: the
    /// section then only shows this mode's settings.
    let showsModeToggle: Bool
    @State private var enabled: Bool
    /// Empty is the host's voice (a Picker tag can't be nil).
    @State private var voice: String
    @State private var memory: Bool
    @State private var personality: Bool
    @State private var saveCalls: Bool
    @State private var billing: GPTLiveBilling
    @State private var apiVoice: String
    @State private var apiMaxMinutes: Int
    @State private var apiHermesCalls: Bool
    /// The API key was picked and waits for the user to confirm the cost.
    @State private var confirmingAPIBilling = false
    @State private var nousVoice: String
    @State private var nousHermesCalls: Bool
    /// Nous credits were picked and wait for the same.
    @State private var confirmingNousBilling = false
    @State private var status: String?
    @State private var isAvailable: Bool?
    @State private var isChecking = false

    init(model: GPTLiveSettingsModel, showsModeToggle: Bool = false) {
        self.model = model
        self.showsModeToggle = showsModeToggle
        // Shown by the mode picker only once this mode is picked, maybe
        // a render before the model catches up.
        _enabled = State(initialValue: model.enabled || !showsModeToggle)
        _voice = State(initialValue: model.voice ?? "")
        _memory = State(initialValue: model.memory)
        _personality = State(initialValue: model.personality)
        _saveCalls = State(initialValue: model.saveCalls)
        _billing = State(initialValue: model.billing)
        _apiVoice = State(initialValue: model.apiVoice ?? "")
        _apiMaxMinutes = State(initialValue: model.apiMaxMinutes)
        _apiHermesCalls = State(initialValue: model.apiHermesCalls)
        _nousVoice = State(initialValue: model.nousVoice ?? "")
        _nousHermesCalls = State(initialValue: model.nousHermesCalls)
        _status = State(initialValue: model.keptStatus?.text)
        _isAvailable = State(initialValue: model.keptStatus?.isAvailable)
    }

    private var billingChoices: [(id: GPTLiveBilling, title: String)] {
        GPTLiveBilling.allCases.map { (id: $0, title: $0.badge) }
    }

    private var apiVoiceChoices: [(id: String, title: String)] { publicVoiceChoices(current: apiVoice) }

    /// The public GPT-Live API's voices, which Nous credits use too.
    private func publicVoiceChoices(current: String) -> [(id: String, title: String)] {
        var choices = [(id: "", title: AppLocalization.string("Server default", table: .voice))]
        choices += GPTLiveVoice.apiNames.map { (id: $0, title: GPTLiveVoice.displayName($0)) }
        if !current.isEmpty, !GPTLiveVoice.isCustom(current), !GPTLiveVoice.apiNames.contains(current) {
            choices.append((id: current, title: current))
        }
        return choices
    }

    private var limitChoices: [(id: Int, title: String)] {
        var minutes = GPTLiveAPICallLimit.choices
        if !minutes.contains(apiMaxMinutes) { minutes.insert(apiMaxMinutes, at: 0) }
        return minutes.map { value -> (id: Int, title: String) in
            guard value > 0 else { return (id: value, title: AppLocalization.string("No limit", table: .voice)) }
            let title = Duration.seconds(value * 60)
                .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated).locale(AppLocalization.formattingLocale))
            return (id: value, title: title)
        }
    }

    private func selectBilling(_ requested: GPTLiveBilling) {
        guard requested != billing else { return }
        switch requested {
        case .subscription: applyBilling(.subscription)
        // Never without saying what it costs.
        case .api: confirmingAPIBilling = true
        case .nous: confirmingNousBilling = true
        }
    }

    private func applyBilling(_ chosen: GPTLiveBilling) {
        billing = chosen
        model.setBilling(chosen)
        // The status line checks the path now chosen.
        Task { await check() }
    }

    private var voiceChoices: [(id: String, title: String)] {
        let options = GPTLiveVoice.all
        var choices = [(id: "", title: AppLocalization.string("Server default", table: .voice))]
        choices += options.map { (id: $0.name, title: $0.label) }
        // A voice saved by a newer build that this one doesn't list.
        if !voice.isEmpty, !GPTLiveVoice.isCustom(voice), !options.contains(where: { $0.name == voice }) {
            choices.append((id: voice, title: voice))
        }
        return choices
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("GPT-Live"), symbol: "waveform.circle", tint: .conduitAccent) {
            if showsModeToggle {
                Toggle("Use GPT-Live for voice", isOn: Binding(
                    get: { enabled },
                    set: { requested in
                        enabled = requested
                        model.setEnabled(requested)
                        if requested { Task { await check() } }
                    }
                ))
            }
            Text("Talk with GPT-Live on the ChatGPT subscription your Hermes server is signed in to, instead of the Hermes speech pipeline. Hermes still does the work: GPT-Live hands requests to background jobs on this profile. The sign-in stays on your Hermes server, and it never falls back to API billing. Turning this on turns Gemini Live and Grok Live off.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            LiveVoiceSetupLink(mode: .gpt)
            LiveVoiceConsentRow(mode: .gptLive)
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
                    Label(isChecking ? AppLocalization.string("Checking…") : AppLocalization.string("Check GPT-Live", table: .voice), systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 44)
                }
                .disabled(isChecking)
                .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.14))
                billingSettings
                switch billing {
                case .subscription:
                    GPTLiveVoicePicker(voice: voice, choices: voiceChoices) { chosen in
                        voice = chosen
                        model.setVoice(chosen.isEmpty ? nil : chosen)
                        // The status line names the voice in use.
                        if status != nil { Task { await check() } }
                    }
                    Text("The voice GPT-Live speaks with. Server default uses the voice set on your Hermes server (voice.gpt_live in the profile's config). The model is set there too. Applies to the next conversation.")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                    Text(AppLocalization.string("Haetsal and Hanul are ChatGPT's Korean voices. Like the others, they speak the call's language. If your ChatGPT plan doesn't offer a voice, the call won't start.", table: .voice))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                case .api:
                    apiSettings
                case .nous:
                    nousSettings
                }
                Toggle("Use Hermes memory", isOn: Binding(
                    get: { memory },
                    set: { requested in
                        memory = requested
                        model.setMemory(requested)
                    }
                ))
                Text("GPT-Live sends Hermes memory to OpenAI. Turning this on takes effect on your next new call, not when reconnecting. Turning it off stops searches immediately.")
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
                Text("GPT-Live talks with the personality in this profile's SOUL.md. SOUL.md is sent to OpenAI with the conversation. Applies to the next conversation.")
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
        .alert("Bill GPT-Live to the API key?", isPresented: $confirmingAPIBilling) {
            Button("Use the API key") { applyBilling(.api) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("GPT-Live calls will use your Hermes server's OpenAI API key, which OpenAI bills per minute of call time, separately from any ChatGPT plan. Your Hermes server has to allow it too (voice.gpt_live.conduit_api_billing in the profile's config).")
        }
        .alert(AppLocalization.string("Bill GPT-Live to Nous credits?", table: .voice), isPresented: $confirmingNousBilling) {
            Button(AppLocalization.string("Use Nous credits", table: .voice)) { applyBilling(.nous) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AppLocalization.string("GPT-Live calls will use the Nous credits of the account your Hermes server is signed in to, billed per second of call time, separately from any ChatGPT plan. Your Hermes server has to allow it too (voice.gpt_live.conduit_nous_billing in the profile's config).", table: .voice))
        }
        .task { if enabled { await check() } }
        .onChange(of: model.enabled) { _, newValue in enabled = newValue }
        .onChange(of: model.voice) { _, newValue in voice = newValue ?? "" }
        .onChange(of: model.memory) { _, newValue in memory = newValue }
        .onChange(of: model.personality) { _, newValue in personality = newValue }
        .onChange(of: model.saveCalls) { _, newValue in saveCalls = newValue }
        .onChange(of: model.billing) { _, newValue in
            // The line is the new billing's as last checked, while it's
            // checked again: applyBilling asked already for a switch made
            // here.
            status = model.keptStatus?.text
            isAvailable = model.keptStatus?.isAvailable
            guard newValue != billing else { return }
            billing = newValue
            Task { await check() }
        }
        .onChange(of: model.apiVoice) { _, newValue in apiVoice = newValue ?? "" }
        .onChange(of: model.apiMaxMinutes) { _, newValue in apiMaxMinutes = newValue }
        .onChange(of: model.apiHermesCalls) { _, newValue in apiHermesCalls = newValue }
        .onChange(of: model.nousVoice) { _, newValue in nousVoice = newValue ?? "" }
        .onChange(of: model.nousHermesCalls) { _, newValue in nousHermesCalls = newValue }
    }

    /// Who pays: the ChatGPT plan, or the API key or Nous credits after a
    /// confirmation.
    @ViewBuilder private var billingSettings: some View {
        ConduitMenuPicker(value: billing, choices: billingChoices, onSelect: selectBilling) {
            Text("Billing").foregroundStyle(.secondary)
        }
        SettingsRowScopeLine("Billing", in: "GPT-Live")
        switch billing {
        case .api:
            Text("Bills your Hermes server's OpenAI API key per minute of call time, separately from any ChatGPT plan. The call screen shows which one a call is on.")
                .scaledFont(.caption)
                .foregroundStyle(.orange)
        case .nous:
            Text(AppLocalization.string("Bills the Nous credits of the account your Hermes server is signed in to, per second of call time, on the iPhone and Apple Watch. The call screen shows what a call is billed to. A failed call never moves to another billing.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.orange)
        case .subscription:
            Text("Bills the ChatGPT subscription your Hermes server is signed in to. A call never moves to the API key on its own.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// The API key's own voice, time limit and Hermes calls.
    @ViewBuilder private var apiSettings: some View {
        GPTLiveVoicePicker(voice: apiVoice, choices: apiVoiceChoices) { chosen in
            apiVoice = chosen
            model.setAPIVoice(chosen.isEmpty ? nil : chosen)
            if status != nil { Task { await check() } }
        }
        Text("The voice GPT-Live speaks with on the API key. Server default uses voice.gpt_live.voice in the profile's config. Applies to the next conversation.")
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        limitPicker
        Text("An API-key call says goodbye and ends when it reaches this limit.")
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        Toggle("Calls from Hermes on the API key", isOn: Binding(
            get: { apiHermesCalls },
            set: { requested in
                apiHermesCalls = requested
                model.setAPIHermesCalls(requested)
            }
        ))
        Text("When Hermes calls you, the call uses the ChatGPT subscription unless this is on.")
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        SettingsRowScopeLine("Calls from Hermes on the API key", in: "GPT-Live")
    }

    @ViewBuilder private var limitPicker: some View {
        ConduitMenuPicker(
            value: apiMaxMinutes,
            choices: limitChoices,
            onSelect: { chosen in
                apiMaxMinutes = chosen
                model.setAPIMaxMinutes(chosen)
            }
        ) {
            Text("Time limit per call").foregroundStyle(.secondary)
        }
        SettingsRowScopeLine("Time limit per call", in: "GPT-Live")
    }

    /// Nous credits' own voice and Hermes calls, and the time limit they
    /// share with the API key. No custom voices: those belong to an OpenAI
    /// account.
    @ViewBuilder private var nousSettings: some View {
        ConduitMenuPicker(value: nousVoice, choices: publicVoiceChoices(current: nousVoice), onSelect: { chosen in
            nousVoice = chosen
            model.setNousVoice(chosen.isEmpty ? nil : chosen)
            if status != nil { Task { await check() } }
        }) {
            Text("Voice").foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("voice.gpt.nous-voice")
        Text(AppLocalization.string("The voice GPT-Live speaks with on Nous credits. Server default uses voice.gpt_live.voice in the profile's config. Applies to the next conversation.", table: .voice))
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        limitPicker
        Text(AppLocalization.string("A call on Nous credits says goodbye and ends when it reaches this limit.", table: .voice))
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        Toggle(AppLocalization.string("Calls from Hermes on Nous credits", table: .voice), isOn: Binding(
            get: { nousHermesCalls },
            set: { requested in
                nousHermesCalls = requested
                model.setNousHermesCalls(requested)
            }
        ))
        .accessibilityIdentifier("voice.gpt.nous-hermes-calls")
        Text("When Hermes calls you, the call uses the ChatGPT subscription unless this is on.")
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        SettingsRowScopeLine("Calls from Hermes on Nous credits", in: "GPT-Live")
    }

    /// The voice picked for a billing; empty is the server's.
    private func pickedVoice(_ billing: GPTLiveBilling) -> String {
        switch billing {
        case .subscription: return voice
        case .api: return apiVoice
        case .nous: return nousVoice
        }
    }

    private func check() async {
        guard !isChecking else { return }
        isChecking = true
        // The billing the picker shows, even while a call Hermes placed
        // would start on the subscription: the line is its, kept under it.
        let asked = billing
        let result = await model.checkAvailability(asked)
        isChecking = false
        switch result {
        case .success(let availability):
            let line: String?
            switch availability {
            // The host reports its own voice; a voice chosen here overrides it.
            case .available(let modelName, let hostVoice?) where pickedVoice(asked).isEmpty:
                line = AppLocalization.string("Available (\(modelName), voice \(hostVoice))", table: .voice)
            // The host answers for its own voice; a custom one can run on
            // another model, so none is named.
            case .available where asked == .api && GPTLiveVoice.isCustom(apiVoice):
                line = AppLocalization.string("Ready")
            case .available(let modelName, _):
                line = AppLocalization.string("Available (\(modelName))", table: .voice)
            default:
                line = availability.userFacingReason
            }
            if let line { model.keepStatus(LiveVoiceStatusLine(text: line, isAvailable: availability.isAvailable), asked) }
            // A switch while it was out asked for a check this one held off.
            guard billing == asked else { return await check() }
            status = line
            isAvailable = availability.isAvailable
        case .failure(let error):
            guard billing == asked else { return await check() }
            isAvailable = false
            status = UserFacingError.message(for: error)
        }
    }
}

struct GPTLiveVoiceSheet: View {
    @ObservedObject var controller: GPTLiveConversationController
    let jobs: VoiceBackgroundJobSupervisor
    /// Passed to the call screen for its own sheets; not observed.
    let appState: AppState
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
            title: "GPT-Live",
            billingBadge: isWaiting ? nil : controller.billing,
            phase: isWaiting ? .connecting : Self.callPhase(controller.phase, microphoneMuted: controller.isMicrophoneMuted),
            waitsToStart: isWaiting,
            statusText: isWaiting ? AppLocalization.string("Connecting…") : statusText,
            note: isWaiting ? nil : controller.limitNote ?? controller.voiceNote,
            transcript: isWaiting ? [] : controller.transcript,
            assistantLabel: { AppLocalization.string("GPT-Live: \($0)", table: .voice) },
            jobs: jobs,
            appState: appState,
            isMicrophoneMuted: controller.isMicrophoneMuted,
            isSpeakerMuted: controller.isSpeakerMuted,
            canMute: controller.isActive && !controller.isEnding,
            // GPT-Live cuts in on its own when you speak over it: no
            // Interrupt button.
            canInterrupt: false,
            onToggleMute: { controller.setMicrophoneMuted(!controller.isMicrophoneMuted) },
            onToggleSpeaker: { controller.setSpeakerMuted(!controller.isSpeakerMuted) },
            // A call still waiting on Hermes has no chat to add a photo to.
            showsCamera: !isWaiting,
            onEnd: onClose,
            onRetry: onRetry,
            // A call still waiting on Hermes has no mode to move yet; one on
            // another profile than the one on screen would save the mode
            // there and start again on it.
            modeSwitch: isWaiting || appState.callProfileOffScreen != nil ? nil : appState.voiceModeSwitch(for: .gptLive),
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
        .onChange(of: controller.voiceNote) { _, note in
            if let note { AccessibilityNotification.Announcement(note).post() }
        }
        .onChange(of: controller.limitNote) { _, note in
            if let note { AccessibilityNotification.Announcement(note).post() }
        }
        // Each turn once, with its final text (not the first fragment).
        .onChange(of: controller.finishedTurn) { _, turn in
            guard let turn else { return }
            AccessibilityNotification.Announcement(turn.speaker == .user
                ? AppLocalization.string("You: \(turn.text)")
                : AppLocalization.string("GPT-Live: \(turn.text)", table: .voice)).post()
        }
    }

    static func callPhase(_ phase: GPTLiveConversationController.Phase, microphoneMuted: Bool) -> LiveVoiceCallPhase {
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

    private var statusText: String {
        switch controller.phase {
        case .idle: return AppLocalization.string("Not connected")
        case .connecting: return AppLocalization.string("Connecting to GPT-Live…", table: .voice)
        case .reconnecting: return AppLocalization.string("Reconnecting…")
        case .listening: return controller.isMicrophoneMuted ? AppLocalization.string("Microphone muted", table: .voice) : AppLocalization.string("Listening")
        case .speaking: return controller.isSpeakerMuted ? AppLocalization.string("Speaking, silenced", table: .voice) : AppLocalization.string("Speaking")
        case .paused: return AppLocalization.string("Paused while another sound plays", table: .voice)
        case .ending: return AppLocalization.string("Ending conversation…", table: .voice)
        case .failed(let message): return message
        }
    }
}
