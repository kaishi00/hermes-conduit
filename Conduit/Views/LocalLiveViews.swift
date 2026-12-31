//
//  LocalLiveViews.swift
//  Conduit
//
//  Local Live's Voice settings. Two modes run on the same speech server:
//  Live > Local (agent mode), where a fast model on the Hermes host holds
//  the conversation and hands the work to Hermes as jobs, and Classic's
//  hands-free option, where every utterance is a Hermes turn. The call
//  itself shares Gemini Live's sheet (GeminiLiveVoiceSheet).
//

import SwiftUI
import UIKit

/// What Voice settings needs to show the Local Live options.
struct LocalLiveSettingsModel {
    var enabled: Bool
    var setEnabled: (Bool) -> Void
    /// Agent mode (Live > Local) rather than Classic's hands-free option.
    var agent: Bool = false
    var setAgent: (Bool) -> Void = { _ in }
    /// Whether agent mode's fast model speaks as the profile's SOUL.md.
    var personality: Bool = false
    var setPersonality: (Bool) -> Void = { _ in }
    /// "Talk over it on the speaker", shared with Qwen, Gemini and Grok Live
    /// and Classic voice: Local Live followed it already, but its page didn't
    /// show it (issue 4234).
    var speakerBargeIn: Bool = false
    var setSpeakerBargeIn: (Bool) -> Void = { _ in }
}

/// The speech server Hermes connects to, and the model address the server
/// asks for each reply.
struct LocalLiveSettingsSection: View {
    @ObservedObject var service: HermesVoiceConfigurationService
    /// Live > Local's section; Classic's hands-free option otherwise.
    var agent = false
    /// Agent mode's own choices (the fast model's personality).
    var model: LocalLiveSettingsModel? = nil

    var body: some View {
        ConduitSettingsSection(
            title: agent ? AppLocalization.string("Local") : AppLocalization.string("Your speech server", table: .voice),
            symbol: "server.rack",
            tint: .conduitAccent
        ) {
            Text(agent
                ? AppLocalization.string("Talk through a speech server you run, with a fast model of your choosing answering right away. Real work goes to Hermes as jobs, with their cards in the call's chat, like the other live modes.", table: .voice)
                : AppLocalization.string("A hands-free call through a speech server you run, such as Hugging Face speech-to-speech. Everything you say goes to Hermes as a turn in the call's chat, and Hermes' reply is spoken as it is written.", table: .voice))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(AppLocalization.string("1. Your speech server", table: .voice))
                .scaledFont(.subheadline.weight(.semibold))
            SpeechServerSettingsView(service: service)
            Text(AppLocalization.string("2. Point the server at Hermes", table: .voice))
                .scaledFont(.subheadline.weight(.semibold))
            SpeechServerVoiceSettingsView(service: service, showsIntro: false)
            if agent {
                Text(AppLocalization.string("3. Your fast model", table: .voice))
                    .scaledFont(.subheadline.weight(.semibold))
                LocalLiveOwnModelToggle(service: service)
                LocalLiveFrontModelSettingsView(service: service)
                if let model {
                    LocalLivePersonalityToggle(model: model)
                    LocalLiveSpeakerBargeInToggle(model: model)
                }
            }
        }
    }
}

/// Agent mode's fast model speaking as the profile's SOUL.md, like the
/// other live modes' "Use Hermes personality" (issue 583).
struct LocalLivePersonalityToggle: View {
    let model: LocalLiveSettingsModel
    @State private var personality: Bool

    init(model: LocalLiveSettingsModel) {
        self.model = model
        _personality = State(initialValue: model.personality)
    }

    var body: some View {
        Toggle("Use Hermes personality", isOn: Binding(
            get: { personality },
            set: { requested in
                personality = requested
                model.setPersonality(requested)
            }
        ))
        Text(AppLocalization.string("Your fast model talks with the personality in this profile's SOUL.md, without reading out actions or emoji. SOUL.md is sent to your fast model's server with the conversation, and a long one can slow a small model's first words. Applies to the next call.", table: .voice))
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
            .onChange(of: model.personality) { _, newValue in personality = newValue }
    }
}

/// "Talk over it on the speaker" on Live > Local's page: the microphone
/// stays open, echo cancelled, while the speech server talks, so the server
/// hears the user over the reply (issue 4234).
struct LocalLiveSpeakerBargeInToggle: View {
    let model: LocalLiveSettingsModel
    @State private var speakerBargeIn: Bool

    init(model: LocalLiveSettingsModel) {
        self.model = model
        _speakerBargeIn = State(initialValue: model.speakerBargeIn)
    }

    var body: some View {
        Toggle("Talk over it on the speaker", isOn: Binding(
            get: { speakerBargeIn },
            set: { requested in
                speakerBargeIn = requested
                model.setSpeakerBargeIn(requested)
            }
        ))
        Text(AppLocalization.string("Experimental. Keeps the microphone open while your speech server talks on the phone's speaker or in the car, with iOS echo cancellation, so you can cut in by speaking. Headphones and AirPods always allow this. Turn it off if the call keeps cutting itself off. Shared by Qwen Live, Gemini Live, Grok Live, Local Live and Classic voice. Applies to the next conversation.", table: .voice) + " " + AppLocalization.string("Calls from Hermes don't use it, so their voice starts right away.", table: .voice))
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
            .onChange(of: model.speakerBargeIn) { _, newValue in speakerBargeIn = newValue }
    }
}

/// A speech server whose own model holds Live > Local's calls
/// (voice.speech_server.own_model) instead of the fast model: a hosted
/// realtime model gets the call's instructions and tools, as Grok Live's
/// does (issue 2438). Saves by itself, like the Hermes answers switch;
/// hidden with a plugin before the setting.
struct LocalLiveOwnModelToggle: View {
    @ObservedObject var service: HermesVoiceConfigurationService
    /// The switch as tapped, while its save is on the way.
    @State private var draft: Bool?
    @State private var isSaving = false
    @State private var errorMessage: String?
    /// The read after a save failed: the page's next check asks again.
    @State private var readFailed = false

    var body: some View {
        if let ownModel = service.speechServerVoice?.ownModel {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(AppLocalization.string("The speech server's own model answers", table: .voice), isOn: Binding(
                    get: { draft ?? ownModel },
                    set: { on in
                        draft = on
                        Task { await save(on) }
                    }
                ))
                .disabled(isSaving)
                .accessibilityIdentifier("voice.localLive.ownModel")
                Text(AppLocalization.string("For a hosted realtime model, such as OpenAI Realtime or Qwen: it holds the call itself with Conduit's instructions and tools, and hands the work to Hermes as jobs. The call's instructions are sent to that server, with this profile's SOUL.md when the personality switch below is on. Classic voice and Apple Watch calls still get Hermes' replies, read aloud by it. Off, your fast model answers.", table: .voice))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .scaledFont(.footnote)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("voice.localLive.ownModel.saveError")
                }
            }
            .onChange(of: service.isLoading) { _, loading in
                guard !loading, readFailed else { return }
                Task {
                    let status = await service.speechServerVoiceStatus()
                    if !status.readFailed {
                        readFailed = false
                        errorMessage = nil
                    }
                }
            }
        }
    }

    private func save(_ on: Bool) async {
        isSaving = true
        defer {
            // Whatever happened, the switch goes back to what the host has.
            // (A profile switch resets Settings' stack, so this view and its
            // service never outlive the profile they were opened for.)
            isSaving = false
            draft = nil
        }
        errorMessage = nil
        let saved = await service.saveSpeechServerOwnModel(on)
        if !saved {
            errorMessage = service.errorMessage ?? AppLocalization.string("Could not load voice settings to save this change.", table: .voice)
        }
        // A save that landed with a read that failed says why, rather than
        // the switch going back to the old value without a word.
        let status = await service.speechServerVoiceStatus()
        readFailed = status.readFailed
        if status.readFailed, saved {
            errorMessage = status.reason
        }
    }
}

/// The fast model Local's calls talk to: any OpenAI-compatible server,
/// saved in the profile's Hermes config (voice.local_live.front_model).
struct LocalLiveFrontModelSettingsView: View {
    @ObservedObject var service: HermesVoiceConfigurationService

    @State private var status: LocalLiveFrontModelStatus?
    @State private var omniStatus: LocalLiveOmniStatus?
    /// The host answered. Until then the fields show the fast model it gave
    /// last time, kept on the phone, and wait (#1533): a kept address has
    /// no user or password to write back.
    @State private var loaded = false
    /// The profile turned the plugin off: how to turn it on (issue 1671).
    @State private var pluginOffReason: String?
    @State private var urlDraft = ""
    @State private var modelDraft = ""
    @State private var keyDraft = ""
    @State private var thinkingDraft = ""
    @State private var audioInputDraft = false
    @State private var visionDraft = false
    @State private var speechURLDraft = ""
    @State private var isSaving = false
    /// A save's error, or a read's that kept what's shown.
    @State private var errorMessage: String?
    /// The last read failed: the page's next check (Check again) reads again.
    @State private var readFailed = false
    /// The profile the fields are for.
    @State private var shownProfile: String?

    static let baseURLKey = "voice.local_live.front_model.base_url"
    static let modelKey = "voice.local_live.front_model.model"
    static let apiKeyKey = "voice.local_live.front_model.api_key"
    static let reasoningEffortKey = "voice.local_live.front_model.reasoning_effort"

    /// What Thinking offers: the model's own default ("", which the plugin
    /// reads as unset) and the levels, with one set by hand kept.
    static func thinkingChoices(keeping effort: String) -> [(id: String, title: String)] {
        let offered: [ReasoningEffortLevel] = [.off, .low, .medium, .high]
        var choices: [(id: String, title: String)] = [(id: "", title: AppLocalization.string("Model default", table: .voice))]
        choices += ReasoningEffortLevel.allCases
            .filter { offered.contains($0) || $0.rawValue == effort }
            .map { (id: $0.rawValue, title: $0.title) }
        if !choices.contains(where: { $0.id == effort }) {
            choices.append((id: effort, title: ReasoningEffortLevel.displayTitle(for: effort)))
        }
        return choices
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(AppLocalization.string("Any OpenAI-compatible server works, on your network (llama.cpp, Ollama, vLLM, LM Studio) or a hosted one. A small, quick model is best: it only talks and hands the work to Hermes.", table: .voice))
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if loaded && status == nil {
                Text(pluginOffReason ?? PluginUpdateAsk.text(AppLocalization.string("Update the Conduit plugin on your Hermes host to use a fast model.", table: .voice)))
                    .scaledFont(.footnote)
                    .foregroundStyle(.orange)
            } else {
                field(AppLocalization.string("Server address"), text: $urlDraft, prompt: "http://192.168.1.20:8080/v1",
                      identifier: "voice.localLive.frontModel.url", keyboard: .URL)
                field(AppLocalization.string("Model"), text: $modelDraft, prompt: "qwen3-4b-instruct",
                      identifier: "voice.localLive.frontModel.model", keyboard: .default)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Key").scaledFont(.subheadline.weight(.semibold))
                        Spacer()
                        Text(status?.hasKey == true ? AppLocalization.string("Set") : AppLocalization.string("None"))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    SecureField(AppLocalization.string("Optional, for a hosted model", table: .voice), text: $keyDraft)
                        .accessibilityLabel(Text("Key"))
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("voice.localLive.frontModel.key")
                }
                // A plugin from before the setting would ignore it.
                if let effort = status?.reasoningEffort {
                    ConduitMenuPicker(
                        value: thinkingDraft,
                        choices: Self.thinkingChoices(keeping: effort),
                        onSelect: { thinkingDraft = $0 }
                    ) {
                        Text(AppLocalization.string("Thinking (setting)")).scaledFont(.subheadline.weight(.semibold))
                    }
                    .accessibilityIdentifier("voice.localLive.frontModel.thinking")
                    Text(AppLocalization.string("For a model that thinks before it answers. Off starts talking soonest, and higher levels think longer. If your model's server refuses the setting, keep Model default.", table: .voice))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if omniStatus != nil {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(AppLocalization.string("Send audio directly to model", table: .voice), isOn: $audioInputDraft)
                            .accessibilityIdentifier("voice.localLive.frontModel.audioInput")
                        Text(AppLocalization.string("Sends your spoken audio directly to an omni fast model, such as MiniCPM-o, instead of text alone.", table: .voice))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(AppLocalization.string("See live video and photos", table: .voice), isOn: $visionDraft)
                            .accessibilityIdentifier("voice.localLive.frontModel.vision")
                        Text(AppLocalization.string("Lets an omni fast model see live 1 fps camera video and photos you share during the call.", table: .voice))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    field(AppLocalization.string("Speech address", table: .voice), text: $speechURLDraft,
                          prompt: "http://192.168.1.20:8011/v1",
                          identifier: "voice.localLive.frontModel.speechURL", keyboard: .URL)
                    Text(AppLocalization.string("Optional. An OpenAI-compatible /audio/speech server, such as a local speech model, so your fast model can talk without a separate WebSocket speech server.", table: .voice))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 16) {
                    Button(AppLocalization.string("Save")) { Task { await save() } }
                        .disabled(isSaving || !hasChanges)
                        .accessibilityIdentifier("voice.localLive.frontModel.save")
                    Spacer()
                    if status?.hasKey == true {
                        Button(AppLocalization.string("Remove key"), role: .destructive) { Task { await removeKey() } }
                            .scaledFont(.footnote)
                            .disabled(isSaving)
                    }
                }
                .buttonStyle(.borderless)
                statusLine
            }
        }
        .disabled(isSaving || !loaded)
        .onAppear(perform: showKept)
        .task(id: service.profile) { await load() }
        // After a read that failed, the page's next check (its Check again
        // too) asks the host again.
        .onChange(of: service.isLoading) { _, loading in
            guard !loading, readFailed else { return }
            Task { await read() }
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        if let errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .scaledFont(.footnote)
                .foregroundStyle(.orange)
        } else if service.speechServerVoice?.ownModel == true {
            // The switch above says who answers: the server's own model, so
            // nothing about the fast model applies.
            EmptyView()
        } else if let status {
            if status.available {
                Label(AppLocalization.string("Calls answer with \(status.model ?? "") and hand the work to Hermes.", table: .voice), systemImage: "checkmark.circle.fill")
                    .scaledFont(.footnote)
                    .foregroundStyle(.green)
                    .accessibilityIdentifier("voice.localLive.frontModel.status")
            } else {
                // Without one, the call still works: Hermes answers each turn.
                Label(status.reason ?? AppLocalization.string("No fast model is set, so Hermes answers each turn itself, which is slower to start talking.", table: .voice),
                      systemImage: status.configured ? "exclamationmark.triangle.fill" : "info.circle")
                    .scaledFont(.footnote)
                    .foregroundStyle(status.configured ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("voice.localLive.frontModel.status")
            }
        }
    }

    private func field(_ title: String, text: Binding<String>, prompt: String, identifier: String, keyboard: UIKeyboardType) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).scaledFont(.subheadline.weight(.semibold))
            TextField(text: text, prompt: Text(verbatim: prompt)) { Text(verbatim: title) }
                .keyboardType(keyboard)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.done)
                .accessibilityIdentifier(identifier)
        }
    }

    private var trimmedURL: String { urlDraft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedModel: String { modelDraft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedSpeechURL: String { speechURLDraft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var hasOmniChanges: Bool {
        guard let omniStatus else { return false }
        return audioInputDraft != omniStatus.audioInput
            || visionDraft != omniStatus.vision
            || trimmedSpeechURL != (omniStatus.speechURL ?? "")
    }

    private var hasChanges: Bool {
        trimmedURL != (status?.baseURL ?? "") || trimmedModel != (status?.model ?? "")
            || thinkingDraft != (status?.reasoningEffort ?? "")
            || !keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || hasOmniChanges
    }

    /// A profile switch starts from that profile's saved values, as the
    /// host gave them last until it answers.
    private func load() async {
        shownProfile = service.profile
        loaded = false
        keyDraft = ""
        showKept()
        await read()
    }

    /// A read that fails keeps what's shown (the service keeps the fast
    /// model the host gave last), says why, and the fields still wait.
    private func read() async {
        let profile = shownProfile
        errorMessage = nil
        let voice = await service.speechServerVoiceStatus()
        guard !Task.isCancelled, shownProfile == profile else { return }
        readFailed = voice.readFailed
        guard !voice.readFailed else {
            errorMessage = voice.reason
            return
        }
        apply(voice)
    }

    private func showKept() {
        status = service.lastFrontModel
        omniStatus = service.speechServerVoice?.omni
        urlDraft = status?.baseURL ?? ""
        modelDraft = status?.model ?? ""
        thinkingDraft = status?.reasoningEffort ?? ""
        audioInputDraft = omniStatus?.audioInput ?? false
        visionDraft = omniStatus?.vision ?? false
        speechURLDraft = omniStatus?.speechURL ?? ""
    }

    private func apply(_ voice: SpeechServerVoiceStatus) {
        pluginOffReason = voice.pluginOff ? voice.reason : nil
        status = voice.frontModel
        omniStatus = voice.omni
        urlDraft = voice.frontModel?.baseURL ?? ""
        modelDraft = voice.frontModel?.model ?? ""
        thinkingDraft = voice.frontModel?.reasoningEffort ?? ""
        audioInputDraft = voice.omni?.audioInput ?? false
        visionDraft = voice.omni?.vision ?? false
        speechURLDraft = voice.omni?.speechURL ?? ""
        loaded = true
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        errorMessage = nil
        if trimmedURL != (status?.baseURL ?? "") {
            guard await save(trimmedURL, for: Self.baseURLKey) else { return }
        }
        if trimmedModel != (status?.model ?? "") {
            guard await save(trimmedModel, for: Self.modelKey) else { return }
        }
        if thinkingDraft != (status?.reasoningEffort ?? "") {
            guard await save(thinkingDraft, for: Self.reasoningEffortKey) else { return }
        }
        if let omniStatus, hasOmniChanges {
            let savedOmni = await service.saveLocalLiveFrontOmni(
                audioInput: audioInputDraft != omniStatus.audioInput ? audioInputDraft : nil,
                vision: visionDraft != omniStatus.vision ? visionDraft : nil,
                speechURL: trimmedSpeechURL != (omniStatus.speechURL ?? "") ? trimmedSpeechURL : nil
            )
            if !savedOmni {
                errorMessage = service.errorMessage ?? AppLocalization.string("Could not load voice settings to save this change.", table: .voice)
                return
            }
            // Update the comparison baseline immediately so a failed follow-up
            // status read cannot leave Save disabled when reversing a saved toggle.
            self.omniStatus?.audioInput = audioInputDraft
            self.omniStatus?.vision = visionDraft
            self.omniStatus?.speechURL = trimmedSpeechURL.isEmpty ? nil : trimmedSpeechURL
        }
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        var keyWritten: Bool?
        if !key.isEmpty {
            guard await save(key, for: Self.apiKeyKey) else { return }
            keyDraft = ""
            keyWritten = true
        }
        applyAfterSave(await service.speechServerVoiceStatus(), keyWritten: keyWritten)
    }

    private func removeKey() async {
        isSaving = true
        defer { isSaving = false }
        errorMessage = nil
        // A typed key left in the field would come back on the next Save.
        keyDraft = ""
        let removed = await save("", for: Self.apiKeyKey)
        applyAfterSave(await service.speechServerVoiceStatus(), keyWritten: removed ? false : nil)
    }

    /// The saved values as read back. A read that failed (or a plugin that
    /// doesn't report them) keeps the fields as they are, rather than
    /// blanking what was just saved; the key indicator still follows a key
    /// write that succeeded. A plugin that has gone shows as gone, not as
    /// the status read before it went, and the drafts stay.
    private func applyAfterSave(_ voice: SpeechServerVoiceStatus, keyWritten: Bool? = nil) {
        guard voice.frontModel != nil else {
            if voice.pluginMissing {
                pluginOffReason = voice.pluginOff ? voice.reason : nil
                status = nil
                return
            }
            if let keyWritten { status?.hasKey = keyWritten }
            return
        }
        apply(voice)
    }

    private func save(_ value: String, for key: String) async -> Bool {
        let saved = await service.save(value: value, for: key)
        if !saved {
            errorMessage = service.errorMessage ?? AppLocalization.string("Could not load voice settings to save this change.", table: .voice)
        }
        return saved
    }
}
