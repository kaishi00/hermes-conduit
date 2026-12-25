import SwiftUI

/// A decision model entered by hand: its name, where it answers, and the key
/// it takes.
struct DecisionModelEntry: Equatable {
    var model = ""
    var endpoint = ""
    var key = ""

    private var name: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var address: String { endpoint.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// What it still needs, or nil when it can be saved. The host checks the
    /// address again: plain http only on the user's own network.
    var problem: String? {
        guard !name.isEmpty, !address.isEmpty else {
            return AppLocalization.string("Enter a model name and an endpoint.", table: .bots)
        }
        guard let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", parts.host?.isEmpty == false else {
            return AppLocalization.string("The endpoint is a full address, such as https://api.openai.com/v1/decisions.", table: .bots)
        }
        guard parts.user == nil, parts.password == nil else {
            return AppLocalization.string("Put the key in its own field, not in the endpoint.", table: .bots)
        }
        return nil
    }

    var setting: VoiceReplyModelSetting {
        VoiceReplyModelSetting(task: HelperModelSlot.workWatch, provider: "custom", model: name, reasoningEffort: nil, baseURL: address)
    }

    /// The parts of the save only a hand entry has.
    var endpointBody: [String: String] {
        let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return secret.isEmpty ? ["base_url": address] : ["base_url": address, "api_key": secret]
    }
}

/// The Test button's answer in words, from the host's short codes.
struct DecisionModelTest: Equatable {
    let works: Bool
    let text: String

    init(works: Bool, text: String) {
        self.works = works
        self.text = text
    }

    init(response: [String: Any]) {
        works = response["works"] as? Bool == true
        let model = response["model"] as? String ?? ""
        if !works {
            text = Self.reason(response["why"] as? String ?? "")
        } else if model.isEmpty {
            text = AppLocalization.string("It works: the helper model answered.", table: .bots)
        } else {
            text = AppLocalization.string("It works: \(model) answered.", table: .bots)
        }
    }

    static func reason(_ code: String) -> String {
        switch code {
        case "no-model-picked": AppLocalization.string("Choose a model first.", table: .bots)
        case "provider-unknown": AppLocalization.string("Hermes doesn’t know this provider.", table: .bots)
        case "endpoint-not-allowed": AppLocalization.string("That endpoint isn’t allowed. Use https, or http only on your own network.", table: .bots)
        case "no-key": AppLocalization.string("Hermes has no key for this provider.", table: .bots)
        case "key-not-readable": AppLocalization.string("The saved key can’t be read. Enter it again.", table: .bots)
        case "plan-used-up": AppLocalization.string("The OpenCode Go plan has almost nothing left for now.", table: .bots)
        case "model-not-resolved": AppLocalization.string("Hermes couldn’t set this model up.", table: .bots)
        case "answer-not-understood": AppLocalization.string("It answered, but not in a way Conduit understands. Check that the endpoint fits the model.", table: .bots)
        case "timed-out": AppLocalization.string("It took too long to answer.", table: .bots)
        case "http-401", "http-403": AppLocalization.string("The provider refused the key.", table: .bots)
        case "http-404": AppLocalization.string("Nothing at that endpoint, or no model by that name.", table: .bots)
        case "http-429": AppLocalization.string("The provider is limiting requests. Try again later.", table: .bots)
        default: AppLocalization.string("Couldn’t reach the model.", table: .bots)
        }
    }
}

extension BotWorkSettings.DecisionModel {
    /// The model row's value.
    var shownModel: String {
        guard model.isEmpty else { return model }
        return isAutomatic ? AppLocalization.string("Automatic") : AppLocalization.string("Choose a Model", table: .bots)
    }

    var formatCaption: String? {
        switch format {
        case .systemone, .decisions:
            AppLocalization.string("A decision model: it picks from fixed answers and says how sure it is.", table: .bots)
        case .chat:
            AppLocalization.string("An ordinary model: it works as the helper, without saying how sure it is.", table: .bots)
        case nil:
            nil
        }
    }
}

/// Who passes findings on between workstreams (Edit Bot > Work >
/// Coordination): the switch, the model from the usual picker or entered by
/// hand, and a test of it.
struct DecisionModelControls: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let decision: BotWorkSettings.DecisionModel
    let botName: String
    /// What the model does for this bot; nil while it does nothing.
    let use: BotWorkSettings.HelperUse?
    @Binding var isOn: Bool
    /// The usual model page, over the slot the model is kept in; nil until
    /// that slot is read.
    let picker: HelperModelPage?
    let save: (DecisionModelEntry, _ confirmed: Bool) async -> HelperModelSaveResult
    /// Nil when the host couldn't be asked.
    let test: () async -> DecisionModelTest?
    /// Whether the key would reach this Hermes unencrypted.
    var sendsKeyInTheOpen = false

    @State private var tested: DecisionModelTest?
    @State private var isTesting = false
    /// The test asked last: one asked of a model since changed says nothing.
    @State private var testNumber = 0

    var body: some View {
        Toggle(AppLocalization.string("Let a Model Pass On Findings", table: .bots), isOn: $isOn)
            .tint(.conduitAccent)
            .accessibilityIdentifier("bot.work.decision.on")
            // An answer is about the model it was asked of. Here, not beside
            // the answer, so switching off counts too.
            .onChange(of: decision) { _, _ in forgetTest() }
            // A new key alone changes nothing shown here.
            .onReceive(NotificationCenter.default.publisher(for: HelperModelSlot.saved)) { note in
                if note.object as? String == HelperModelSlot.workWatch { forgetTest() }
            }
        caption(AppLocalization.string("When a workstream finds or changes something, this model decides which others should hear about it. It’s sent the finding and what the others are working on. Off: they only message each other themselves.", table: .bots))
        if decision.isOn {
            if let picker {
                NavigationLink {
                    picker
                } label: {
                    ModelChooserLinkRow(
                        title: AppLocalization.string("Decision Model", table: .bots),
                        value: decision.shownModel,
                        detail: decision.endpoint.isEmpty ? decision.provider : AppLocalization.string("Entered by Hand", table: .bots)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("bot.work.decision.model")
            }
            if !decision.endpoint.isEmpty { caption(decision.endpoint) }
            if let words = decision.formatCaption { caption(words) }
            if let use { caption(Self.about(use, automatic: decision.isAutomatic, botName: botName)) }
            AdaptiveStack(spacing: 10) {
                NavigationLink {
                    DecisionModelEntryPage(decision: decision, sendsKeyInTheOpen: sendsKeyInTheOpen, save: save)
                } label: {
                    Text(decision.endpoint.isEmpty
                        ? AppLocalization.string("Enter One by Hand", table: .bots)
                        : AppLocalization.string("Edit Endpoint", table: .bots))
                }
                .buttonStyle(.settings)
                .accessibilityIdentifier("bot.work.decision.byHand")
                Button {
                    Task { @MainActor in await runTest() }
                } label: {
                    if isTesting { ProgressView() } else { Text(AppLocalization.string("Test", table: .bots)) }
                }
                .buttonStyle(.settings)
                .disabled(isTesting || (decision.model.isEmpty && !decision.isAutomatic))
                .accessibilityIdentifier("bot.work.decision.test")
            }
            if let tested {
                caption(tested.text, tint: tested.works ? .secondary : .red)
                    .accessibilityIdentifier("bot.work.decision.tested")
            }
        }
    }

    /// What the helper does, and with none picked, what does it now.
    static func about(_ use: BotWorkSettings.HelperUse, automatic: Bool, botName: String) -> String {
        let job = switch use {
        case .decides:
            AppLocalization.string("It only decides who hears about a finding. It doesn’t write \(botName)’s replies or do the work, so a decision model such as Jev or a small, fast chat model is enough.", table: .bots)
        case .reads:
            AppLocalization.string("A helper model reads what workstreams report while they work and tells \(botName) when one may affect another. A small, fast model is enough.", table: .bots)
        }
        return automatic ? job + " " + AppLocalization.string("Automatic normally uses \(botName)’s main chat model.", table: .bots) : job
    }

    private func forgetTest() {
        testNumber += 1
        tested = nil
        isTesting = false
    }

    @MainActor
    private func runTest() async {
        guard !isTesting else { return }
        testNumber += 1
        let asked = testNumber
        isTesting = true
        tested = nil
        let answer = await test()
            ?? DecisionModelTest(works: false, text: AppLocalization.string("Couldn’t run the test. Try again.", table: .bots))
        guard asked == testNumber else { return }
        isTesting = false
        tested = answer
    }

    private func caption(_ text: String, tint: Color = .secondary) -> some View {
        Text(verbatim: text).scaledFont(.footnote).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
    }
}

/// Edit Bot > Work > Coordination > Enter One by Hand.
struct DecisionModelEntryPage: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    let decision: BotWorkSettings.DecisionModel
    /// Saves the entry; `confirmed` answers Hermes' price check.
    var sendsKeyInTheOpen = false
    let save: (DecisionModelEntry, _ confirmed: Bool) async -> HelperModelSaveResult

    @State private var entry: DecisionModelEntry
    @State private var isSaving = false
    @State private var refusal: String?
    @State private var warning: String?

    init(decision: BotWorkSettings.DecisionModel, sendsKeyInTheOpen: Bool = false,
         save: @escaping (DecisionModelEntry, Bool) async -> HelperModelSaveResult) {
        self.decision = decision
        self.sendsKeyInTheOpen = sendsKeyInTheOpen
        self.save = save
        // The key is never read back, so its field starts empty.
        _entry = State(initialValue: decision.endpoint.isEmpty
            ? DecisionModelEntry() : DecisionModelEntry(model: decision.model, endpoint: decision.endpoint))
    }

    var body: some View {
        SettingsDetailContainer {
            ConduitSettingsSection(title: AppLocalization.string("Decision Model", table: .bots), symbol: "arrow.triangle.branch", tint: .blue) {
                field(AppLocalization.string("Model Name", table: .bots), id: "model") {
                    TextField(text: $entry.model, prompt: Text(verbatim: "gpt-6-luna")) { EmptyView() }
                }
                field(AppLocalization.string("Endpoint"), id: "endpoint") {
                    TextField(text: $entry.endpoint, prompt: Text(verbatim: "https://api.openai.com/v1/decisions")) { EmptyView() }
                        .keyboardType(.URL)
                }
                if !entry.endpoint.isEmpty, let problem = entry.problem {
                    caption(problem, tint: .red)
                }
                field(AppLocalization.string("API key"), id: "key") {
                    SecureField(
                        decision.hasKey
                            ? AppLocalization.string("Saved. Type to replace it.", table: .bots)
                            : AppLocalization.string("Leave empty if it needs none", table: .bots),
                        text: $entry.key
                    )
                    .textContentType(.password)
                }
                caption(AppLocalization.string("The key stays on your Hermes computer and isn’t shown again.", table: .bots))
                if sendsKeyInTheOpen {
                    caption(AppLocalization.string("This Hermes is reached without encryption, so the key is sent that way too. Save it only on a network you trust.", table: .bots))
                        .accessibilityIdentifier("bot.work.decision.key.open")
                }
                Button {
                    Task { @MainActor in await submit(confirmed: false) }
                } label: {
                    if isSaving { ProgressView() } else { Text(AppLocalization.string("Save")) }
                }
                .buttonStyle(.settingsPrimary)
                .disabled(isSaving || entry.problem != nil)
                .accessibilityIdentifier("bot.work.decision.save")
                if let refusal { caption(refusal, tint: .red) }
            }
        }
        .navigationTitle(AppLocalization.string("Enter One by Hand", table: .bots))
        .alert(
            AppLocalization.string("Use This Model?", table: .bots),
            isPresented: Binding(get: { warning != nil }, set: { if !$0 { warning = nil } }),
            presenting: warning
        ) { _ in
            Button(AppLocalization.string("Use It Anyway")) { Task { @MainActor in await submit(confirmed: true) } }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: { Text(verbatim: $0) }
    }

    @MainActor
    private func submit(confirmed: Bool) async {
        guard !isSaving, entry.problem == nil else { return }
        isSaving = true
        refusal = nil
        defer { isSaving = false }
        switch await save(entry, confirmed) {
        case .saved:
            entry.key = ""
            dismiss()
        case .refused(let why): refusal = why
        case .needsConfirmation(let note): warning = note
        }
    }

    private func field(_ title: String, id: String, @ViewBuilder input: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).scaledFont(.subheadline.weight(.semibold))
            input()
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .disabled(isSaving)
                .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 44).conduitGlassSurface(cornerRadius: 14)
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityIdentifier("bot.work.decision.\(id)")
        }
    }

    private func caption(_ text: String, tint: Color = .secondary) -> some View {
        Text(verbatim: text).scaledFont(.footnote).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
    }
}
