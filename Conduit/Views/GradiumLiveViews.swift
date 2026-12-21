//
//  GradiumLiveViews.swift
//  Conduit
//
//  Interpreter voice mode: its Voice settings section. The conversation
//  itself shows in Gemini Live's sheet, since both run on one controller.
//

import SwiftUI

/// What Voice settings needs to show the Interpreter option.
struct GradiumLiveSettingsModel {
    var enabled: Bool
    var setEnabled: (Bool) -> Void
    /// Asks the Hermes host whether it can relay Interpreter.
    var checkAvailability: () async -> Result<GradiumLiveAvailability, Error>
    /// Save calls to the Hermes host's session history (Sessions > Voice).
    var saveCalls: Bool = true
    var setSaveCalls: (Bool) -> Void = { _ in }
    /// The status line as its last check said, kept on the phone (#1533).
    var keptStatus: LiveVoiceStatusLine? = nil
    var keepStatus: (LiveVoiceStatusLine) -> Void = { _ in }
}

struct GradiumLiveSettingsSection: View {
    let model: GradiumLiveSettingsModel
    /// Off when Voice settings picks the mode with its own picker: the
    /// section then only shows this mode's settings.
    let showsModeToggle: Bool
    @State private var enabled: Bool
    @State private var saveCalls: Bool
    @State private var status: String?
    @State private var isAvailable: Bool?
    @State private var isChecking = false

    init(model: GradiumLiveSettingsModel, showsModeToggle: Bool = false) {
        self.model = model
        self.showsModeToggle = showsModeToggle
        // Shown by the mode picker only once this mode is picked, maybe
        // a render before the model catches up.
        _enabled = State(initialValue: model.enabled || !showsModeToggle)
        _saveCalls = State(initialValue: model.saveCalls)
        _status = State(initialValue: model.keptStatus?.text)
        _isAvailable = State(initialValue: model.keptStatus?.isAvailable)
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Interpreter"), symbol: "person.2.wave.2.fill", tint: .conduitAura) {
            if showsModeToggle {
                Toggle("Use Interpreter for voice", isOn: Binding(
                    get: { enabled },
                    set: { requested in
                        enabled = requested
                        model.setEnabled(requested)
                        if requested { Task { await check() } }
                    }
                ))
            }
            Text("Speak in one language and hear it in another, live. Your voice goes to Gradium through your Hermes server, which adds its GRADIUM_API_KEY; nothing is sent to a chat and Hermes does no work on the call. Turning this on turns the other live modes off.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            Text("Gradium bills 15 credits a second. The free plan's 20,000 credits a month is about 22 minutes; after that a paid plan is needed.")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            LiveVoiceConsentRow(mode: .gradiumLive)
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
                    Label(isChecking ? AppLocalization.string("Checking…") : AppLocalization.string("Check Interpreter", table: .voice), systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 44)
                }
                .disabled(isChecking)
                .conduitGlassControl(cornerRadius: 16, tint: .conduitAura.opacity(0.14))
                Text("The target language and voice are set on your Hermes server (voice.gradium_s2s in the profile's config).")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Save calls to Sessions", isOn: Binding(
                    get: { saveCalls },
                    set: { requested in
                        saveCalls = requested
                        model.setSaveCalls(requested)
                    }
                ))
                Text("Each call's transcript is saved to your Hermes server's history and shows under Voice in Sessions. Needs an up-to-date Hermes notifier plugin. Shared by every live voice mode. Applies to the next conversation.")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task { if enabled { await check() } }
        .onChange(of: model.enabled) { _, newValue in enabled = newValue }
        .onChange(of: model.saveCalls) { _, newValue in saveCalls = newValue }
    }

    private func check() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        switch await model.checkAvailability() {
        case .success(let availability):
            let line: String?
            switch availability {
            case .available(let language, let voiceID):
                if let voiceID {
                    line = AppLocalization.string("Available (voice \(voiceID), translating to \(language))", table: .voice)
                } else {
                    line = AppLocalization.string("Available (translating to \(language))", table: .voice)
                }
            default:
                line = PluginUpdateAsk.reason(availability.userFacingReason)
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
