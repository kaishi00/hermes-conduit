import SwiftUI
import UIKit

/// Edit Bot > Events: rules that bring an email, a Slack message, a
/// message on any other platform the bot's gateway serves, or a webhook
/// route's delivery (an MCP event's too) into its Bot Chat, as a notice or
/// a turn (docs/FEATURE_MAP.md "Connector events in a
/// Bot Chat"; notifier #1626). The plugin keeps them in the bot's profile,
/// so every device agrees, and each save goes there at once.
struct BotEventsView: View {
    let profile: String
    let botName: String

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var rules: ConnectorEventRules?
    @State private var loadFailed = false
    /// Bumped by each read, save and delete, so a read they overtook is dropped.
    @State private var loadGeneration = 0

    var body: some View {
        SettingsDetailContainer {
            if let rules {
                content(rules)
            } else if loadFailed {
                ConduitSettingsSection(title: AppLocalization.string("Events", table: .bots), symbol: "exclamationmark.triangle", tint: .orange) {
                    Text(AppLocalization.string("Couldn’t load the event rules.", table: .bots))
                        .foregroundStyle(.secondary)
                    Button(AppLocalization.string("Try Again")) {
                        Task { await load() }
                    }
                    .buttonStyle(.settings)
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
            }
        }
        .navigationTitle(AppLocalization.string("Events", table: .bots))
        .task(id: appState.isConnected) {
            if rules == nil { await load() }
        }
        // Recent Events again on a pull, and back from a rule's page, so an
        // event sent to try a rule shows what became of it.
        .refreshable { await load() }
        // The rules are this dashboard's: another dashboard's page never
        // saves through them (as a room's approvals close on a switch).
        .onChange(of: appState.activeDashboardID) { _, _ in dismiss() }
        .onAppear {
            if rules != nil { Task { await load() } }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text)
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func content(_ rules: ConnectorEventRules) -> some View {
        ConduitSettingsSection(title: AppLocalization.string("Events", table: .bots), symbol: "tray.and.arrow.down", tint: .conduitAccent) {
            if !rules.supported {
                Text(AppLocalization.string("This Hermes can’t bring events to a Bot Chat yet. Update Hermes to use these rules.", table: .bots))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            caption(AppLocalization.string("Bring messages that reach \(botName) on email, Slack or another platform it’s connected to, and webhook or MCP events, into its Bot Chat. They’re shown as outside content, never as your words.", table: .bots))
            ForEach(rules.rules) { rule in
                NavigationLink {
                    ConnectorEventRuleEditor(rule: rule, sources: rules.sources, webhookRoutes: rules.webhookRoutes,
                                             botName: botName, isNew: false, save: save, remove: remove,
                                             preview: rules.supportsPreview ? preview : nil)
                } label: {
                    SettingsLinkRow(title: rule.shownName, value: Self.summary(rule))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("bot.events.rule.\(rule.id)")
            }
            NavigationLink {
                ConnectorEventRuleEditor(rule: .new(source: rules.sources.first ?? "email"), sources: rules.sources,
                                         webhookRoutes: rules.webhookRoutes, botName: botName, isNew: true,
                                         save: save, remove: nil, preview: rules.supportsPreview ? preview : nil)
            } label: {
                SettingsLinkRow(title: AppLocalization.string("Add Rule", table: .bots))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("bot.events.add")
        }
        if !rules.log.isEmpty {
            ConduitSettingsSection(title: AppLocalization.string("Recent Events", table: .bots), symbol: "clock", tint: .secondary) {
                ForEach(rules.log.prefix(20)) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: Self.outcome(entry.outcome))
                                .scaledFont(.footnote.weight(.semibold))
                                .foregroundStyle(Self.tint(entry.outcome))
                            Text(entry.at, style: .relative)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Text(verbatim: [entry.sender, entry.headline].filter { !$0.isEmpty }.joined(separator: " · "))
                            .scaledFont(.footnote)
                            .lineLimit(2)
                        if !entry.detail.isEmpty {
                            caption(entry.detail)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    static func summary(_ rule: ConnectorEventRule) -> String {
        guard rule.enabled else { return AppLocalization.string("Off") }
        return rule.delivery == .wake
            ? AppLocalization.string("Turn", table: .bots)
            : AppLocalization.string("Notice", table: .bots)
    }

    static func outcome(_ outcome: ConnectorEventLogEntry.Outcome) -> String {
        switch outcome {
        case .delivered: return AppLocalization.string("Delivered", table: .bots)
        case .queued: return AppLocalization.string("Queued")
        case .held: return AppLocalization.string("Held (too many this hour)", table: .bots)
        case .blocked: return AppLocalization.string("Blocked")
        case .duplicate: return AppLocalization.string("Already shown", table: .bots)
        case .failed: return AppLocalization.string("Not delivered", table: .bots)
        }
    }

    static func tint(_ outcome: ConnectorEventLogEntry.Outcome) -> Color {
        switch outcome {
        case .delivered: return .green
        case .queued, .duplicate: return .secondary
        case .held, .blocked: return .orange
        case .failed: return .red
        }
    }

    private func load() async {
        guard appState.servesConnectorEvents, appState.isConnected else {
            loadFailed = rules == nil
            return
        }
        // Only the newest read or write answers: a read that a later read, a
        // save or a delete overtook answers from before it, so it's dropped
        // rather than put the old rule back.
        loadGeneration += 1
        let generation = loadGeneration
        do {
            let answer = try await appState.connectorEventsClient(profile: profile).load()
            guard generation == loadGeneration else { return }
            rules = answer
            loadFailed = false
        } catch {
            guard generation == loadGeneration else { return }
            loadFailed = rules == nil
        }
    }

    /// Saves a rule, new or changed; false when the plugin didn't take it.
    private func save(_ rule: ConnectorEventRule) async -> Bool {
        let client = appState.connectorEventsClient(profile: profile)
        guard let answer = try? await (rule.id.isEmpty ? client.add(rule) : client.update(rule)) else {
            // The save may have landed before its answer was lost: the list
            // reads what the host keeps before Try again.
            await load()
            return false
        }
        loadGeneration += 1
        rules = answer
        return true
    }

    /// Test Rule: this bot's own rules, on the dashboard the editor opened on.
    private func preview(_ rule: ConnectorEventRule, _ sample: ConnectorEventSample) async throws -> ConnectorEventPreviewOutcome {
        try await appState.connectorEventsClient(profile: profile).preview(rule, sample: sample)
    }

    private func remove(_ rule: ConnectorEventRule) async -> Bool {
        guard let answer = try? await appState.connectorEventsClient(profile: profile).remove(rule.id) else {
            await load()
            return false
        }
        loadGeneration += 1
        rules = answer
        return true
    }
}

/// One rule: where events come from, which ones, and how they reach the
/// Bot Chat. Saved with Save, so a half-typed filter never fires.
struct ConnectorEventRuleEditor: View {
    let sources: [String]
    let webhookRoutes: [ConnectorWebhookRoute]
    let botName: String
    let isNew: Bool
    let save: (ConnectorEventRule) async -> Bool
    let remove: ((ConnectorEventRule) async -> Bool)?
    /// Tests the unsaved rule on a made-up sample; nil when the plugin can't.
    let preview: ((ConnectorEventRule, ConnectorEventSample) async throws -> ConnectorEventPreviewOutcome)?

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var rule: ConnectorEventRule
    @State private var senders: String
    @State private var chats: String
    @State private var words: String
    @State private var events: String
    @State private var isSaving = false
    @State private var failed = false
    @State private var confirmsDelete = false
    /// Other was picked: the platform is typed.
    @State private var typesSource = false
    @State private var sample = ConnectorEventSample()
    @State private var isTesting = false
    /// Set while the editor is on screen: a test that answers after it was left
    /// (Back, another dashboard) isn't spoken over the screen that replaced it.
    @State private var isOnScreen = false
    /// The last test's answer, with the rule and sample it was asked for: an
    /// edit to either hides it until the rule is tested again.
    @State private var tested: (asked: PreviewAsked, outcome: ConnectorEventPreviewOutcome?)?
    private struct PreviewAsked: Equatable {
        let rule: ConnectorEventRule
        let sample: [String: String]
    }
    private static let other = "\u{0}other"

    init(rule: ConnectorEventRule, sources: [String], webhookRoutes: [ConnectorWebhookRoute] = [], botName: String,
         isNew: Bool, save: @escaping (ConnectorEventRule) async -> Bool,
         remove: ((ConnectorEventRule) async -> Bool)?,
         preview: ((ConnectorEventRule, ConnectorEventSample) async throws -> ConnectorEventPreviewOutcome)? = nil) {
        self.sources = sources.contains(rule.source) ? sources : sources + [rule.source]
        self.webhookRoutes = ConnectorWebhookRoute.rows(listed: webhookRoutes, ruleRoutes: rule.routes)
        self.botName = botName
        self.isNew = isNew
        self.save = save
        self.remove = remove
        self.preview = preview
        _rule = State(initialValue: rule)
        _senders = State(initialValue: rule.senders.joined(separator: ", "))
        _chats = State(initialValue: rule.chats.joined(separator: ", "))
        _words = State(initialValue: rule.words.joined(separator: ", "))
        _events = State(initialValue: rule.events.joined(separator: ", "))
    }

    private func picks(_ route: ConnectorWebhookRoute) -> Binding<Bool> {
        Binding(
            get: { rule.routes.contains { $0.caseInsensitiveCompare(route.name) == .orderedSame } },
            set: { on in
                rule.routes.removeAll { $0.caseInsensitiveCompare(route.name) == .orderedSame }
                if on { rule.routes.append(route.name) }
            }
        )
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text)
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        SettingsDetailContainer {
            if failed {
                Text(AppLocalization.string("Couldn’t save that rule. Try again.", table: .bots))
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            let sourceName = ConnectorEventSource.name(rule.source)
            ConduitSettingsSection(title: AppLocalization.string("From"), symbol: ConnectorEventSource.symbol(sourceName), tint: .conduitAccent) {
                TextField(AppLocalization.string("Name (optional)", table: .bots), text: $rule.name)
                ConduitMenuPicker(
                    value: typesSource ? Self.other : rule.source,
                    choices: sources.map { source in
                        (id: source, title: source == ConnectorEventSource.webhook
                            ? AppLocalization.string("Webhook or MCP Event", table: .bots)
                            : ConnectorEventSource.name(source))
                    }
                        + [(id: Self.other, title: AppLocalization.string("Other"))],
                    onSelect: { picked in
                        if picked == Self.other {
                            // Other again keeps the platform being typed.
                            if !typesSource { rule.source = "" }
                            typesSource = true
                        } else {
                            typesSource = false
                            rule.source = picked
                        }
                    }
                ) {
                    Text(AppLocalization.string("Platform", table: .bots)).foregroundStyle(.secondary)
                }
                if typesSource {
                    // Any platform this bot's gateway serves, by Hermes' name for it (irc, google_chat).
                    TextField(AppLocalization.string("Platform", table: .bots), text: $rule.source)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if rule.isWebhook {
                    webhookFilters
                } else {
                    TextField(AppLocalization.string("Senders", table: .bots), text: $senders)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    caption(AppLocalization.string("Addresses, names or ids, separated by commas. @example.com matches a whole domain.", table: .bots))
                    TextField(AppLocalization.string("Chats or channels", table: .bots), text: $chats)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField(AppLocalization.string("Words", table: .bots), text: $words)
                    caption(AppLocalization.string("A message matches when it has any one of these words. Leave all three empty to bring every \(sourceName) message \(botName) gets.", table: .bots))
                }
            }
            ConduitSettingsSection(title: AppLocalization.string("In the Bot Chat", table: .bots), symbol: "bubble.left.and.text.bubble.right", tint: .blue) {
                ConduitMenuPicker(
                    value: rule.delivery,
                    choices: [
                        (id: ConnectorEventRule.Delivery.notice, title: AppLocalization.string("Notice", table: .bots)),
                        (id: ConnectorEventRule.Delivery.wake, title: AppLocalization.string("Turn", table: .bots)),
                    ],
                    onSelect: { rule.delivery = $0 }
                ) {
                    Text(AppLocalization.string("Shown As", table: .bots)).foregroundStyle(.secondary)
                }
                caption(rule.delivery == .wake
                    ? AppLocalization.string("\(botName) takes a turn on it in its Bot Chat, as outside content that isn’t from you and isn’t approval to act.", table: .bots)
                    : AppLocalization.string("A note in the Bot Chat and a notification. \(botName) sees it next time you write but doesn’t answer it.", table: .bots))
                ConduitMenuPicker(
                    value: rule.content,
                    choices: [
                        (id: ConnectorEventRule.Content.excerpt, title: AppLocalization.string("Headline and Start", table: .bots)),
                        (id: ConnectorEventRule.Content.full, title: AppLocalization.string("The Message Too", table: .bots)),
                    ],
                    onSelect: { rule.content = $0 }
                ) {
                    Text(AppLocalization.string("Content", table: .bots)).foregroundStyle(.secondary)
                }
                caption(rule.content == .full
                    ? AppLocalization.string("The headline and the message, up to 4,000 characters.", table: .bots)
                    : AppLocalization.string("The headline and the first 500 characters.", table: .bots))
                Toggle(AppLocalization.string("Bot Chat Only", table: .bots), isOn: $rule.botChatOnly)
                    .tint(.conduitAccent)
                caption(rule.isWebhook
                    ? (rule.botChatOnly
                        ? AppLocalization.string("The route’s own run doesn’t start: the event only comes to the Bot Chat.", table: .bots)
                        : AppLocalization.string("The route’s own run starts as usual, and the event also comes to the Bot Chat.", table: .bots))
                    : (rule.botChatOnly
                        ? AppLocalization.string("The message’s own chat doesn’t answer it: it only comes to the Bot Chat.", table: .bots)
                        : AppLocalization.string("The message’s own chat answers it as usual, and it also comes to the Bot Chat.", table: .bots)))
                Toggle(AppLocalization.string("On"), isOn: $rule.enabled)
                    .tint(.conduitAccent)
            }
            if preview != nil, !draft.source.isEmpty {
                testSection
            }
            if let remove, !isNew {
                SettingsCard {
                    Button(AppLocalization.string("Delete Rule", table: .bots), role: .destructive) {
                        confirmsDelete = true
                    }
                    .buttonStyle(.settings)
                }
                .confirmationDialog(AppLocalization.string("Delete this rule?", table: .bots), isPresented: $confirmsDelete,
                                    titleVisibility: .visible) {
                    Button(AppLocalization.string("Delete Rule", table: .bots), role: .destructive) {
                        Task {
                            isSaving = true
                            let done = await remove(rule)
                            isSaving = false
                            if done { dismiss() } else { failed = true }
                        }
                    }
                }
            }
        }
        .disabled(isSaving)
        .onChange(of: appState.activeDashboardID) { _, _ in dismiss() }
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
        .navigationTitle(isNew ? AppLocalization.string("New Rule", table: .bots) : rule.shownName)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isSaving {
                    ProgressView()
                } else {
                    Button(AppLocalization.string("Save")) {
                        Task { await commit() }
                    }
                    .disabled(rule.source.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("bot.events.save")
                }
            }
        }
    }

    /// A webhook rule's filters: the routes (an MCP event subscription is
    /// one), the event types and the words.
    @ViewBuilder
    private var webhookFilters: some View {
        if webhookRoutes.isEmpty {
            caption(AppLocalization.string("No webhook routes or MCP event subscriptions reach \(botName) yet. Add one in Hermes, and it shows here.", table: .bots))
        } else {
            ForEach(webhookRoutes) { route in
                Toggle(isOn: picks(route)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: route.title)
                        if !route.subtitle.isEmpty {
                            Text(verbatim: route.subtitle)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                .tint(.conduitAccent)
                .accessibilityIdentifier("bot.events.route.\(route.name)")
            }
            caption(AppLocalization.string("Pick none to bring events from every route.", table: .bots))
        }
        TextField(AppLocalization.string("Event types", table: .bots), text: $events)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        caption(AppLocalization.string("Separated by commas, such as Issue or pull_request. Add the action after a dot for only that: Issue.create.", table: .bots))
        TextField(AppLocalization.string("Words", table: .bots), text: $words)
        caption(AppLocalization.string("An event matches when it has any one of these words. Leave both empty to bring every event from the routes you picked.", table: .bots))
    }

    /// The rule as Save would send it: typed lists split, the platform trimmed.
    private var draft: ConnectorEventRule {
        var draft = rule
        draft.senders = ConnectorEventRule.list(senders)
        draft.chats = ConnectorEventRule.list(chats)
        draft.words = ConnectorEventRule.list(words)
        draft.events = ConnectorEventRule.list(events)
        draft.source = draft.source.trimmingCharacters(in: .whitespaces).lowercased()
        return draft
    }

    private var previewAsked: PreviewAsked {
        let draft = draft
        return PreviewAsked(rule: draft, sample: sample.fields(isWebhook: draft.isWebhook))
    }

    /// Test Rule: a made-up event checked against the unsaved rule, in the
    /// saved rules' order. The sample's fields follow the platform's shape,
    /// and what's typed stays while the platform is changed.
    @ViewBuilder
    private var testSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Test Rule", table: .bots), symbol: "checkmark.seal", tint: .green) {
            caption(AppLocalization.string("Use a sample. No event is sent and no rule is saved.", table: .bots))
            if draft.isWebhook {
                TextField(AppLocalization.string("Webhook or MCP Event", table: .bots), text: $sample.route)
                    .disabled(isTesting)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField(AppLocalization.string("Event types", table: .bots), text: $sample.eventType)
                    .disabled(isTesting)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField(AppLocalization.string("Event action", table: .bots), text: $sample.action)
                    .disabled(isTesting)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } else {
                TextField(AppLocalization.string("Senders", table: .bots), text: $sample.sender)
                    .disabled(isTesting)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField(AppLocalization.string("Chats or channels", table: .bots), text: $sample.place)
                    .disabled(isTesting)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            TextField(AppLocalization.string("Sample headline", table: .bots), text: $sample.headline)
                .disabled(isTesting)
            TextField(AppLocalization.string("Sample message", table: .bots), text: $sample.text, axis: .vertical)
                .lineLimit(2...6)
                .disabled(isTesting)
            HStack {
                Button(AppLocalization.string("Run Test", table: .bots)) {
                    Task { await runTest() }
                }
                .disabled(isTesting || previewAsked.sample.isEmpty)
                .accessibilityIdentifier("bot.events.test")
                Spacer()
                if isTesting {
                    ProgressView()
                } else if let tested, tested.asked == previewAsked {
                    Text(verbatim: Self.previewWords(tested.outcome))
                        .scaledFont(.footnote)
                        .foregroundStyle(tested.outcome == .match ? Color.green : Color.secondary)
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("bot.events.test.result")
                }
            }
        }
    }

    /// What a test answered; nil is a test that couldn't run.
    static func previewWords(_ outcome: ConnectorEventPreviewOutcome?) -> String {
        switch outcome {
        case .match: return AppLocalization.string("This rule matches.", table: .bots)
        case .noMatch: return AppLocalization.string("This rule does not match.", table: .bots)
        case .shadowed: return AppLocalization.string("An earlier rule matches first.", table: .bots)
        case .off: return AppLocalization.string("This rule is off.", table: .bots)
        case nil: return AppLocalization.string("Couldn’t test the rule.", table: .bots)
        }
    }

    private func runTest() async {
        guard let preview, !isTesting else { return }
        let asked = previewAsked
        let typed = sample
        isTesting = true
        tested = nil
        let outcome = try? await preview(asked.rule, typed)
        isTesting = false
        tested = (asked, outcome)
        // The answer appears beside the button: say it, so VoiceOver needn't look for it,
        // unless the rule was edited meanwhile and the page hides it, or the editor was left.
        if isOnScreen, asked == previewAsked {
            UIAccessibility.post(notification: .announcement, argument: Self.previewWords(outcome))
        }
    }

    private func commit() async {
        let saved = draft
        isSaving = true
        let done = await save(saved)
        isSaving = false
        if done { dismiss() } else { failed = true }
    }
}
