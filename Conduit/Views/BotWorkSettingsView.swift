import SwiftUI

/// Edit Bot > Work: how a bot's Bot Chat coordinates its work. Whether it
/// does at all, what it may do itself, how many workstreams run at once,
/// what a restart does with cut-off work, and what its workstreams ask
/// approval for (designs/bot-mode-coordinator C.4, C.7, C.11). The plugin
/// keeps them, so each change saves as it's made and every device agrees.
struct BotWorkSettingsView: View {
    let profile: String
    let botName: String
    /// The Work panel's tip led here: the helper's page opens over this one,
    /// once, when both are read.
    var opensHelper = false
    /// It opened: until then the tip stays, so a read that failed can be
    /// tried again from it.
    var onOpenedHelper: () -> Void = {}

    @EnvironmentObject private var appState: AppState
    @State private var showsHelper = false
    @State private var openedHelper = false
    @State private var settings: BotWorkSettings?
    @State private var loadFailed = false
    @State private var isSaving = false
    /// How many changes were sent, so a read begun before one is known to be older.
    @State private var saves = 0
    /// The settings read asked last.
    @State private var reads = 0
    @State private var saveFailed = false
    /// The Workstream Model page's pick: it sets the provider, then the
    /// model, and the model's write saves the two together.
    @State private var pickedProvider = ""
    /// Hermes' helper model slot the plugin's work watch reads with, in
    /// this bot's profile; nil until read, or on a plugin without it.
    @State private var watchSlot: HelperModelSlot?
    /// Names the newest slot read: an older one that answers later is
    /// dropped.
    @State private var watchReads = 0
    /// The watch budget's Custom fields, shown only while Custom is picked
    /// and saved only by its Apply button.
    @State private var budgetDraft = WatchBudgetDraft()

    var body: some View {
        // Settings' own page: cards with their names over them, menus for
        // choices and captions inside the card, so Work reads like the
        // Settings tab (Eric 2026-11-05).
        SettingsDetailContainer {
            if let settings {
                content(settings)
                    // One change at a time: a tap while one saves isn't lost unseen.
                    .disabled(isSaving)
            } else if loadFailed {
                ConduitSettingsSection(title: AppLocalization.string("Work (workstreams)", table: .bots), symbol: "exclamationmark.triangle", tint: .orange) {
                    Text(AppLocalization.string("Couldn’t load the work settings.", table: .bots))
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
        .navigationTitle(AppLocalization.string("Work (workstreams)", table: .bots))
        .navigationDestination(isPresented: $showsHelper) {
            if let watchSlot { helperPage(watchSlot) }
        }
        .onChange(of: settings?.helperUse != nil && watchSlot != nil, initial: true) { _, ready in
            guard opensHelper, ready, !openedHelper else { return }
            openedHelper = true
            showsHelper = true
            onOpenedHelper()
        }
        // Again when the connection comes back: a page opened while the
        // app reconnects (just back in the foreground) read nothing.
        .task(id: appState.isConnected) {
            if settings == nil { await load() }
            await readWatchSlot()
        }
        // Back from its page, or set on Models & providers meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: HelperModelSlot.saved)) { _ in
            Task { await readWatchSlot() }
            // The host names the model it now asks, and which request it takes.
            if settings?.decision != nil { Task { await load() } }
        }
        .onChange(of: settings?.watchBudget, initial: true) { _, budget in
            if let budget { budgetDraft.committed(budget) }
        }
        // Hidden with Work or Coordination off: steps not applied go, also
        // the ones moved from a saved Custom pair.
        .onChange(of: settings.map { Self.showsWatchBudget($0) }) { _, shown in
            guard shown != true else { return }
            budgetDraft = WatchBudgetDraft(settings?.watchBudget ?? .standard)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text)
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func content(_ settings: BotWorkSettings) -> some View {
        if saveFailed {
            Text(AppLocalization.string("Couldn’t save that change. Try again.", table: .bots))
                .scaledFont(.footnote)
                .foregroundStyle(.red)
                .padding(.horizontal, 16)
        }
        ConduitSettingsSection(title: AppLocalization.string("Work (workstreams)", table: .bots), symbol: "arrow.triangle.branch", tint: .conduitAccent) {
            if settings.unavailable != nil {
                Text(AppLocalization.string("Workstreams can’t run on this Hermes.", table: .bots))
                if let reason = settings.unavailable {
                    caption(reason)
                }
            }
            Toggle(AppLocalization.string("Coordinate Work", table: .bots), isOn: binding(\.isOnSetting))
                .tint(.conduitAccent)
            caption(settings.isOn
                ? AppLocalization.string("\(botName) starts a chat of its own for longer tasks, works on them in the background, and tells you in its Bot Chat when they’re done.", table: .bots)
                : AppLocalization.string("\(botName) does everything in its Bot Chat itself. Work that’s already running carries on.", table: .bots))
            if settings.isOn {
                ConduitMenuPicker(
                    value: settings.policy,
                    choices: Self.policyChoices(settings),
                    onSelect: { binding(\.policy).wrappedValue = $0 }
                ) {
                    Text(AppLocalization.string("What It Does Itself", table: .bots)).foregroundStyle(.secondary)
                }
                caption(Self.policyCaption(settings.policy, botName: botName))
                let stepChoices = Self.quickStepsChoices(settings)
                if settings.policy == .lookups, let steps = settings.quickSteps, stepChoices.count > 1 {
                    ConduitMenuPicker(
                        value: steps,
                        choices: stepChoices,
                        onSelect: { binding(\.quickSteps).wrappedValue = $0 }
                    ) {
                        Text(AppLocalization.string("Steps in One Turn", table: .bots)).foregroundStyle(.secondary)
                    }
                    caption(AppLocalization.string("\(botName) does up to \(String(steps)) steps of a task in its Bot Chat. A task that needs more carries on in the background.", table: .bots))
                }
                Stepper(value: binding(\.maxRunning), in: 1...settings.maxRunningLimit) {
                    LabeledContent(AppLocalization.string("Running at Once", table: .bots)) {
                        Text(verbatim: "\(settings.maxRunning)")
                    }
                }
                caption(AppLocalization.string("When this many are running, \(botName) waits for one to finish or sends new work to one that’s already on it.", table: .bots))
                caption(AppLocalization.string("One waiting on its own background job counts too, since it carries on by itself.", table: .bots))
            }
        }
        if settings.isOn, settings.managedWork != nil {
            ConduitSettingsSection(title: AppLocalization.string("New Way of Working (Beta)", table: .bots), symbol: "sparkles", tint: .orange) {
                Toggle(AppLocalization.string("Use It for This Bot", table: .bots), isOn: binding(\.usesManagedWork))
                    .tint(.conduitAccent)
                    .accessibilityIdentifier("bot.work.managed")
                caption(AppLocalization.string("You talk to each workstream directly, and workstreams tell each other what matters, so \(botName) has less to pass on. Conduit turns this on unless you turn it off here. Work that’s already running carries on either way.", table: .bots))
            }
        }
        if settings.isOn, let coordination = settings.coordination {
            ConduitSettingsSection(title: AppLocalization.string("Coordination", table: .bots), symbol: "point.3.connected.trianglepath.dotted", tint: .blue) {
                ConduitMenuPicker(
                    value: coordination,
                    choices: [
                        (id: BotWorkSettings.Coordination.ask, title: AppLocalization.string("Ask Me First", table: .bots)),
                        (id: BotWorkSettings.Coordination.auto, title: AppLocalization.string("Automatic")),
                        (id: BotWorkSettings.Coordination.off, title: AppLocalization.string("Off")),
                    ],
                    onSelect: { binding(\.coordination).wrappedValue = $0 }
                ) {
                    Text(AppLocalization.string("Between Workstreams", table: .bots)).foregroundStyle(.secondary)
                }
                caption(Self.coordinationCaption(coordination, botName: botName))
                if coordination != .off {
                    caption(AppLocalization.string("This doesn’t change what workstreams may do: their approvals stay as set under Safety.", table: .bots))
                    // Only Automatic passes anything on by itself. Under Ask
                    // Me First the same model reads along, as before,
                    // unless the bot works the new way: nothing does then.
                    if coordination == .auto, let decision = settings.decision {
                        decisionControls(decision)
                    } else if let watchSlot, settings.managedWork != true {
                        // The same slot as Models & providers > Helper
                        // models, in this bot's profile.
                        NavigationLink {
                            helperPage(watchSlot)
                        } label: {
                            ModelChooserLinkRow(title: AppLocalization.string("Watch Model", table: .bots), value: watchSlot.value)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("bot.work.watchModel")
                        caption(DecisionModelControls.about(.reads, automatic: false, botName: botName))
                    }
                    if let limit = settings.autoSendLimit {
                        ConduitMenuPicker(
                            value: limit,
                            choices: BotWorkSettings.autoSendLimits.map { (id: $0, title: String($0)) },
                            onSelect: { binding(\.autoSendLimit).wrappedValue = $0 }
                        ) {
                            Text(AppLocalization.string("Automatic Updates per Hour", table: .bots)).foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("bot.work.autoSendLimit")
                        caption(AppLocalization.string("Each workstream can receive this many automatic updates in any hour (default: 8). Your messages don’t count. Higher limits can use more tokens and let loops run longer.", table: .bots))
                    }
                    watchBudgetControls(settings)
                }
            }
        }
        if settings.isOn {
            ConduitSettingsSection(title: AppLocalization.string("Workstream Model", table: .bots), symbol: "cpu", tint: .purple) {
                NavigationLink {
                    // Hermes' per-session reasoning, as the Model sheet offers
                    // it, beside the model it runs with.
                    BotModelPicker(
                        provider: providerBinding, model: modelBinding, allowsInherit: true,
                        inheritTitle: AppLocalization.string("Same as Bot Chat", table: .bots),
                        // Shown from the start, so the first pick keeps the
                        // page open for its reasoning; on Same as Bot Chat a
                        // level runs the Bot Chat's model at it.
                        reasoning: ModelChooserReasoning(
                            effort: effortBinding.wrappedValue ?? "",
                            inheritTitle: AppLocalization.string("Default"),
                            set: { effortBinding.wrappedValue = $0.isEmpty ? nil : $0 }
                        )
                    )
                } label: {
                    // The model and provider as the catalog names them.
                    let lines = ModelChooserLinkRow.lines(
                        pick: settings.workstreamModel.flatMap { $0.followsBotChat ? nil : ModelChooserPick(provider: $0.provider, model: $0.model) },
                        providers: appState.keptModelProviders(),
                        defaultTitle: AppLocalization.string("Same as Bot Chat", table: .bots),
                        reasoning: effortBinding.wrappedValue.flatMap { $0.isEmpty ? nil : ReasoningEffortLevel.displayTitle(for: $0) },
                        hiding: appState.modelVisibility
                    )
                    ModelChooserLinkRow(title: AppLocalization.string("Model"), value: lines.value, detail: lines.detail)
                }
                .buttonStyle(.plain)
                caption(AppLocalization.string("New workstreams start on this model, and so does new work sent to an older one, unless you changed that one’s model in its chat. When your words to \(botName) name another model for a task, that one workstream runs on it, and its card says so. A turn that’s already running keeps its own.", table: .bots))
            }
            ConduitSettingsSection(title: AppLocalization.string("Safety"), symbol: "checkmark.shield", tint: .green) {
                ConduitMenuPicker(
                    value: settings.afterRestart,
                    choices: [
                        (id: BotWorkSettings.AfterRestart.continue, title: AppLocalization.string("Continue Safe Work", table: .bots)),
                        (id: BotWorkSettings.AfterRestart.ask, title: AppLocalization.string("Ask Me First", table: .bots)),
                    ],
                    onSelect: { binding(\.afterRestart).wrappedValue = $0 }
                ) {
                    Text(AppLocalization.string("After a Restart", table: .bots)).foregroundStyle(.secondary)
                }
                caption(AppLocalization.string("Work cut off during a step that can change things always waits for you. This is for the rest.", table: .bots))
                ConduitMenuPicker(
                    value: settings.approvals,
                    choices: [
                        (id: BotWorkSettings.Approvals.chats, title: AppLocalization.string("Same as Chats", table: .bots)),
                        (id: BotWorkSettings.Approvals.ask, title: AppLocalization.string("Ask Me First", table: .bots)),
                        (id: BotWorkSettings.Approvals.off, title: AppLocalization.string("Don’t Ask", table: .bots)),
                    ],
                    onSelect: { binding(\.approvals).wrappedValue = $0 }
                ) {
                    Text(AppLocalization.string("Approvals in Workstreams", table: .bots)).foregroundStyle(.secondary)
                }
                caption(Self.approvalsCaption(settings, botName: botName))
            }
        }
    }

    /// The helper's page, in the words of the row that opens it.
    private func helperPage(_ slot: HelperModelSlot) -> HelperModelPage {
        HelperModelPage(slot: slot, settings: watchModelSettings, job: settings?.helperUse.map { HelperModelJob(use: $0, botName: botName) })
    }

    /// The model that passes findings on, over this bot's own slot.
    private func decisionControls(_ decision: BotWorkSettings.DecisionModel) -> some View {
        DecisionModelControls(
            decision: decision,
            botName: botName,
            use: settings?.helperUse,
            isOn: binding(\.passesOnFindings),
            picker: watchSlot.map(helperPage),
            save: { await appState.setDecisionModel($0, confirmed: $1, profile: profile) },
            test: { await appState.testDecisionModel(profile: profile) },
            sendsKeyInTheOpen: appState.connection.map { ConnectionURLPolicy.isReadableOnTheWay($0.baseUrl) } ?? false
        )
    }

    /// The watch budget's controls, only where the host sent a valid pair
    /// and work and coordination are on. A missing or invalid pair is a
    /// legacy host: no controls, and no watch_budget change is ever sent.
    @ViewBuilder
    private func watchBudgetControls(_ settings: BotWorkSettings) -> some View {
        if let budget = Self.shownWatchBudget(settings) {
            let choice = budgetDraft.choice(over: budget)
            ConduitMenuPicker(
                value: choice,
                choices: Self.watchBudgetChoices(),
                onSelect: { chooseWatchBudget($0) }
            ) {
                Text(AppLocalization.string("Watch Budget", table: .bots)).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("bot.work.watchBudget")
            if budgetDraft.saving != nil {
                // The pick shows at once; the limits are the old ones until
                // the plugin answers with this one.
                HStack(spacing: 8) {
                    ProgressView()
                    caption(AppLocalization.string("Saving…"))
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("bot.work.watchBudget.saving")
            }
            caption(Self.watchBudgetLimitsCaption())
            caption(Self.watchBudgetCaption())
            if choice == .custom {
                Stepper(value: $budgetDraft.reads, in: BotWorkSettings.WatchBudget.readsRange) {
                    LabeledContent(AppLocalization.string("Helper Model Reads per Hour", table: .bots)) {
                        Text(verbatim: "\(budgetDraft.reads)")
                    }
                }
                .accessibilityIdentifier("bot.work.watchBudget.reads")
                Stepper(value: $budgetDraft.wakeups, in: BotWorkSettings.WatchBudget.wakeupsRange) {
                    LabeledContent(AppLocalization.string("Bot Chat Wakeups per Hour", table: .bots)) {
                        Text(verbatim: "\(budgetDraft.wakeups)")
                    }
                }
                .accessibilityIdentifier("bot.work.watchBudget.wakeups")
                Button(AppLocalization.string("Apply", table: .bots)) {
                    applyCustomBudget()
                }
                .buttonStyle(.settingsPrimary)
                .disabled(isSaving || customBudgetChange == nil)
                .accessibilityIdentifier("bot.work.watchBudget.apply")
            }
        }
    }

    private var customBudgetChange: BotWorkSettings? {
        guard let settings else { return nil }
        return Self.customBudgetSettings(from: settings, reads: budgetDraft.reads, wakeups: budgetDraft.wakeups)
    }

    private func chooseWatchBudget(_ choice: BotWorkSettings.WatchBudget.Preset) {
        guard let old = settings, !isSaving, let current = Self.shownWatchBudget(old),
              let budget = budgetDraft.pick(choice, over: current) else { return }
        var new = old
        new.watchBudget = budget
        saveWatchBudget(new, from: old)
    }

    private func applyCustomBudget() {
        guard let old = settings, !isSaving, let new = customBudgetChange else { return }
        budgetDraft.apply()
        saveWatchBudget(new, from: old)
    }

    private func saveWatchBudget(_ new: BotWorkSettings, from old: BotWorkSettings) {
        Haptics.light()
        Task {
            let saved = await save(new, from: old)
            budgetDraft.finished(saved: saved)
        }
    }

    /// Whether the watch budget's controls show: Work on, Coordination not
    /// off, and a valid pair from a host that takes one.
    static func showsWatchBudget(_ settings: BotWorkSettings) -> Bool {
        shownWatchBudget(settings) != nil
    }

    /// The pair those controls start from, or nil where they don't show.
    static func shownWatchBudget(_ settings: BotWorkSettings) -> BotWorkSettings.WatchBudget? {
        guard settings.isOn, let coordination = settings.coordination, coordination != .off else { return nil }
        return settings.watchBudget
    }

    static func watchBudgetChoices() -> [(id: BotWorkSettings.WatchBudget.Preset, title: String)] {
        [
            (id: .economy, title: AppLocalization.string("Economy", table: .bots)),
            (id: .standard, title: AppLocalization.string("Standard")),
            (id: .high, title: AppLocalization.string("High")),
            (id: .custom, title: AppLocalization.string("Custom")),
        ]
    }

    /// A Custom Apply's new settings, or nil when unchanged or out of bounds.
    static func customBudgetSettings(from settings: BotWorkSettings, reads: Int, wakeups: Int) -> BotWorkSettings? {
        guard showsWatchBudget(settings), let budget = BotWorkSettings.WatchBudget(reads: reads, wakeups: wakeups),
              budget != settings.watchBudget else { return nil }
        var new = settings
        new.watchBudget = budget
        return new
    }

    static func watchBudgetLimitsCaption() -> String {
        AppLocalization.string("Each rolling hour: Economy allows 10 reads and 4 wakeups, Standard allows 30 reads and 12 wakeups, and High allows 120 reads and 48 wakeups.", table: .bots)
    }

    static func watchBudgetCaption() -> String {
        AppLocalization.string("A read is the helper model reading what workstreams report; a wakeup is a turn started in the bot’s Bot Chat. Higher limits may spend more tokens; lower limits may miss checks or delay alerts. These limits don’t cap total tokens or ordinary work completion updates, and they don’t change how many workstreams run at once or what they’re allowed to do.", table: .bots)
    }

    /// What the Bot Chat may do itself, by what the user notices rather than
    /// by tools (Eric 2026-11-08, notifier issue 619). Everything Here only
    /// where the plugin takes it.
    static func policyChoices(_ settings: BotWorkSettings) -> [(id: BotWorkSettings.Policy, title: String)] {
        var choices: [(id: BotWorkSettings.Policy, title: String)] = [
            (id: .lookups, title: AppLocalization.string("Quick Things Here", table: .bots))
        ]
        if settings.policies.contains(.open) || settings.policy == .open {
            choices.append((id: .open, title: AppLocalization.string("Everything Here", table: .bots)))
        }
        choices.append((id: .strict, title: AppLocalization.string("Only Coordinates", table: .bots)))
        return choices
    }

    /// The step counts the plugin takes, with the bot's own when it isn't
    /// one of them.
    static func quickStepsChoices(_ settings: BotWorkSettings) -> [(id: Int, title: String)] {
        var counts = settings.quickStepsChoices.filter { $0 > 0 }
        if let steps = settings.quickSteps, !counts.contains(steps) { counts.append(steps) }
        return counts.sorted().map { (id: $0, title: String($0)) }
    }

    /// What the chosen setting means, in what the user will notice.
    static func policyCaption(_ policy: BotWorkSettings.Policy, botName: String) -> String {
        switch policy {
        case .open:
            return AppLocalization.string("\(botName) does everything in its Bot Chat, and runs work in the background only when you ask or it’s clearly long. The chat is busy while it works.", table: .bots)
        case .strict:
            return AppLocalization.string("Everything but cards, maps, notifications, memories and its questions to you runs in the background, so its Bot Chat is always free to talk.", table: .bots)
        case .lookups, .off:
            return AppLocalization.string("\(botName) answers and does quick things in its Bot Chat. Anything that takes longer runs in the background, and you’re told there when it’s done.", table: .bots)
        }
    }

    /// What the Coordination choice means, in what the user will notice.
    static func coordinationCaption(_ coordination: BotWorkSettings.Coordination, botName: String) -> String {
        switch coordination {
        case .ask:
            return AppLocalization.string("\(botName) follows what each workstream finds and changes. When one affects another, it tells you what it recommends and asks before it starts, stops or redirects work.", table: .bots)
        case .auto:
            return AppLocalization.string("\(botName) keeps its workstreams in step on its own. When one affects another, it can start, stop or redirect work, and tells you in a line when it did.", table: .bots)
        case .off:
            return AppLocalization.string("\(botName) only passes on what its workstreams report.", table: .bots)
        }
    }

    /// What the workstreams' approvals choice means on this bot.
    static func approvalsCaption(_ settings: BotWorkSettings, botName: String) -> String {
        switch settings.approvals {
        case .chats where settings.chatApprovals == "off":
            return AppLocalization.string("Approvals are off for this bot in Hermes, so its chats and workstreams run without asking.", table: .bots)
        case .chats:
            return AppLocalization.string("Workstreams ask for approval as this bot’s chats do in Hermes.", table: .bots)
        case .ask where settings.chatApprovals == "off":
            return AppLocalization.string("Approvals are off for this bot in Hermes, so no approval card comes. Its workstreams are told to wait for your own go-ahead before a step that can’t be undone.", table: .bots)
        case .ask:
            return AppLocalization.string("Before a step that can’t be undone, workstreams wait for your own go-ahead, never \(botName)’s alone.", table: .bots)
        case .off:
            return AppLocalization.string("Workstreams run commands without asking for approval. Commands Hermes never runs stay blocked.", table: .bots)
        }
    }

    /// A control's binding: shows the change at once, saves it, and puts
    /// it back if the plugin didn't keep it.
    private func binding<Value: Equatable>(_ keyPath: WritableKeyPath<BotWorkSettings, Value>) -> Binding<Value> {
        Binding(
            get: { (settings ?? BotWorkSettings())[keyPath: keyPath] },
            set: { value in
                guard let old = settings, old[keyPath: keyPath] != value, !isSaving else { return }
                var new = old
                new[keyPath: keyPath] = value
                Haptics.light()
                settings = new
                Task { await save(new, from: old) }
            }
        )
    }

    /// The workstream model's reasoning: nil for the model's default.
    private var effortBinding: Binding<String?> {
        Binding(
            get: { settings?.workstreamModel.flatMap { $0.reasoningEffort.isEmpty ? nil : $0.reasoningEffort } },
            set: { effort in
                guard let old = settings, !isSaving else { return }
                var new = old
                var picked = old.workstreamModel ?? BotWorkSettings.Model(model: "")
                picked.reasoningEffort = effort ?? ""
                // Same as Bot Chat with no level of its own is the bot's own.
                new.workstreamModel = picked.followsBotChat && picked.reasoningEffort.isEmpty ? nil : picked
                guard new.workstreamModel != old.workstreamModel else { return }
                Haptics.light()
                settings = new
                Task { await save(new, from: old) }
            }
        )
    }

    /// The picker's provider: kept until its model comes.
    private var providerBinding: Binding<String> {
        Binding(
            get: { pickedProvider.isEmpty ? (settings?.workstreamModel?.provider ?? "") : pickedProvider },
            set: { pickedProvider = $0 }
        )
    }

    /// The picker's model: saves the pick with its provider ("" for the
    /// Bot Chat's own).
    private var modelBinding: Binding<String> {
        Binding(
            get: { settings?.workstreamModel?.model ?? "" },
            set: { model in
                let provider = pickedProvider
                pickedProvider = ""
                guard let old = settings, !isSaving else { return }
                // A new model, or Same as Bot Chat, keeps the reasoning
                // picked for the last one.
                let effort = old.workstreamModel?.reasoningEffort ?? ""
                let picked = model.isEmpty && effort.isEmpty ? nil : BotWorkSettings.Model(
                    model: model, provider: model.isEmpty ? "" : provider, reasoningEffort: effort)
                guard picked != old.workstreamModel else { return }
                var new = old
                new.workstreamModel = picked
                Haptics.light()
                settings = new
                Task { await save(new, from: old) }
            }
        )
    }

    /// The work watch's slot in this bot's profile, as the Helper models
    /// pages set it.
    private var watchModelSettings: VoiceReplyModelSettingsModel {
        appState.helperModelSettings(task: HelperModelSlot.workWatch, inProfile: profile)
    }

    /// Kept first, then Hermes, tried as often as the settings' read. A
    /// read that fails keeps what was shown; only the newest read's answer
    /// is shown.
    private func readWatchSlot() async {
        watchReads += 1
        let read = watchReads
        // A save keeps its pick at once, so the row shows it even when the
        // read after it fails.
        if let kept = appState.keptHelperModels(inProfile: profile)?.first(where: { $0.id == HelperModelSlot.workWatch }) {
            watchSlot = kept
        }
        for attempt in 0..<Self.loadAttempts {
            if attempt > 0 {
                try? await Task.sleep(for: .seconds(attempt))
                if Task.isCancelled { return }
            }
            if let loaded = try? await appState.loadHelperModels(inProfile: profile) {
                guard read == watchReads else { return }
                watchSlot = loaded.first { $0.id == HelperModelSlot.workWatch }
                return
            }
            if Task.isCancelled || read != watchReads { return }
        }
    }

    /// A read can miss while the dashboard's bridge settles (a reconnect, a
    /// busy plugin), so it tries again twice, a second and then two apart,
    /// before saying it couldn't (Eric 2026-11-03).
    private func load() async {
        loadFailed = false
        for attempt in 0..<Self.loadAttempts {
            if attempt > 0 {
                try? await Task.sleep(for: .seconds(attempt))
                if Task.isCancelled { return }
            }
            let before = saves
            reads += 1
            let asked = reads
            if let loaded = await appState.loadBotWorkSettings(profile: profile) {
                // A change made meanwhile is newer than what this read saw,
                // and its save answers with the whole settings.
                // Of two reads, the one asked last knows more.
                if settings == nil || (saves == before && asked == reads) { settings = loaded }
                return
            }
            if Task.isCancelled { return }
        }
        if settings == nil { loadFailed = true }
    }

    static let loadAttempts = 3

    @discardableResult
    private func save(_ new: BotWorkSettings, from old: BotWorkSettings) async -> Bool {
        isSaving = true
        saves += 1
        defer { isSaving = false }
        if let saved = await appState.saveBotWorkSettings(new, from: old, profile: profile) {
            saveFailed = false
            settings = saved
            return true
        } else {
            saveFailed = true
            settings = old
            return false
        }
    }
}

/// What the watch budget's controls show over the pair the plugin confirmed:
/// Custom's steppers until Apply lands, and a pick on its way.
struct WatchBudgetDraft: Equatable {
    typealias Budget = BotWorkSettings.WatchBudget

    var reads: Int
    var wakeups: Int
    /// Custom's steppers are this device's, not the confirmed pair's.
    private(set) var isEditing = false
    /// The choice being saved, not confirmed yet.
    private(set) var saving: Budget.Preset?

    init(_ budget: Budget = .standard) {
        reads = budget.reads
        wakeups = budget.wakeups
    }

    func choice(over confirmed: Budget) -> Budget.Preset {
        saving ?? (isEditing ? .custom : confirmed.preset)
    }

    /// The plugin's pair as it's read or saved; steps not applied stay.
    mutating func committed(_ budget: Budget) {
        guard !isEditing else { return }
        reads = budget.reads
        wakeups = budget.wakeups
    }

    /// A choice in the menu: the pair to save, or nil when there's nothing
    /// to save (Custom opens its steppers, or the pair is already that one).
    mutating func pick(_ choice: Budget.Preset, over confirmed: Budget) -> Budget? {
        guard let budget = Budget.budget(for: choice) else {
            if !isEditing {
                reads = confirmed.reads
                wakeups = confirmed.wakeups
                isEditing = true
            }
            return nil
        }
        isEditing = false
        reads = confirmed.reads
        wakeups = confirmed.wakeups
        guard budget != confirmed else { return nil }
        saving = choice
        return budget
    }

    /// Apply: the steppers stay a draft until it lands, even over a saved
    /// Custom pair, so a failed one can be tried again as it was.
    mutating func apply() {
        isEditing = true
        saving = .custom
    }

    mutating func finished(saved: Bool) {
        if saved { isEditing = false }
        saving = nil
    }
}
