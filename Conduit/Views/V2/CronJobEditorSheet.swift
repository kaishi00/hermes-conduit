//
//  CronJobEditorSheet.swift
//  Conduit
//
//  New and Edit for a scheduled job (#819): name, prompt, schedule and
//  delivery, saved through the dashboard's POST/PUT /api/cron/jobs. The
//  schedule is picked as a time on chosen days, a repeat, one run, or
//  typed as Hermes reads it, with the plain-words line the Scheduled list
//  shows. The blueprint gallery fills one of Hermes' ready-made jobs and
//  creates it on the server.
//

import SwiftUI

struct CronJobEditorSheet: View {
    enum Target: Identifiable {
        case create
        case edit(CronJob)

        var id: String {
            switch self {
            case .create: return "create"
            case .edit(let job): return "edit:\(job.id)"
            }
        }
    }

    let target: Target
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    /// Opened from V2's Tasks: the job is the profile's Tasks shows, maybe
    /// another combined dashboard's in place (`AppState.tasksScope`).
    @Environment(\.readsFarTasks) private var readsFarTasks
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @State private var draft = CronJobDraft()
    @State private var original = CronJobDraft()
    @State private var targets: [CronDeliveryTarget] = []
    @State private var seeded = false
    @State private var isSaving = false
    @State private var error: String?
    /// The far profile it opened on, if any: its save goes there or nowhere.
    @State private var openedOn: ChatsFarProfileFocus?
    /// "Let the bot act on it" for a job delivered to a Bot Chat; off, its
    /// report just shows there (cron_bot_chat).
    @State private var botActs = false
    @State private var originalBotActs = false
    /// The profile's models for the Model page.
    @State private var providers: [ProviderInfo] = []
    /// Hermes answered the models read: only then is a model picked.
    @State private var modelsAnswered = false
    @State private var modelsFailed = false
    /// Counts the models reads, so only the last one asked lands.
    @State private var modelsRead = 0
    /// The script, run-mode, monitor and skills fold.
    @State private var showsAdvanced = false
    /// Whether this Hermes keeps change monitors and continuity (0.21.6+).
    @State private var supportsAdvancedRun = false

    private var editedJob: CronJob? {
        if case .edit(let job) = target { return job }
        return nil
    }

    private var hasChanges: Bool {
        editedJob == nil || !draft.updates(from: original).isEmpty || botChoiceChanged
    }

    /// The job goes to a Bot Chat on a host whose plugin keeps the choice.
    private var offersBotChoice: Bool {
        appState.offersCronBotChatChoice && CronDeliveryTarget.deliversToBotChat(draft.deliver)
    }

    private var botChoiceChanged: Bool {
        offersBotChoice && botActs != originalBotActs
    }

    private var zoneLabel: String? {
        ProfileTimeZone.scheduleZoneLabel(profileSetting: appState.activeProfileTimeZoneSetting)
    }

    var body: some View {
        appState.readingTasksRuntime(if: readsFarTasks) { editor }
            .closesWhenTasksFarProfileEnds($openedOn)
    }

    private var editor: some View {
        NavigationStack {
            // Settings' own page, as Edit Bot (Eric 2026-11-05).
            SettingsDetailContainer {
                if let error, !error.isEmpty {
                    Text(error)
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 16)
                }
                ConduitSettingsSection(title: AppLocalization.string("Name"), symbol: "textformat", tint: .conduitAccent) {
                    TextField(AppLocalization.string("Name, like Morning brief"), text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.sentences)
                }
                ConduitSettingsSection(title: AppLocalization.string("Prompt"), symbol: "text.bubble", tint: .blue) {
                    TextField(AppLocalization.string("What Hermes should do each time", table: .tasks), text: $draft.prompt, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(3...10)
                }
                CronScheduleEditor(schedule: $draft.schedule, zoneLabel: zoneLabel)
                if draft.runsAgent {
                    modelSection
                }
                deliverySection
                if offersBotChoice {
                    botChoiceSection
                }
                advancedSection
            }
            .tint(.conduitAccent)
            .navigationTitle(editedJob == nil ? AppLocalization.string("New scheduled job", table: .tasks) : AppLocalization.string("Edit scheduled job", table: .tasks))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button(editedJob == nil ? AppLocalization.string("Create") : AppLocalization.string("Save")) {
                            save()
                        }
                        .disabled(!draft.canSave || !hasChanges)
                    }
                }
            }
        }
        .interactiveDismissDisabled(isSaving || (seeded && (draft != original || botChoiceChanged)))
        .task { await appState.actingOnTasksRuntime(if: readsFarTasks) { await seed() } }
        .onChange(of: appState.inboxAvailability) { _, availability in
            targets = CronDeliveryTarget.whenInboxAnswers(targets, availability)
        }
        .onAppear {
            if providers.isEmpty {
                providers = appState.readingTasksRuntime(if: readsFarTasks) { appState.keptModelProviders() }
            }
        }
        // Read again when the run mode turns on the Model row, as a script-only job's edit can.
        .task(id: "\(appState.activeProfile ?? "")|\(draft.runsAgent)") {
            // A job that runs no agent shows no Model row to read for.
            guard draft.runsAgent else { return }
            await appState.actingOnTasksRuntime(if: readsFarTasks) {
                await loadModels()
                // Hermes fetches a stale provider list in the background
                // meanwhile (issue 1807).
                await ModelCatalogSettle.readAgain { await loadModels() }
            }
        }
    }

    /// The job's model and reasoning, on the shared Model page; the
    /// profile's by default, so a change there reaches the job too.
    private var modelSection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Model"), symbol: "cpu", tint: .conduitAccent) {
            TaggedModelChooserLink(
                defaultTitle: AppLocalization.string("Profile default"),
                choice: TaggedModelChoice(defaultTag: "", selection: draft.modelTag),
                catalog: ModelChooserCatalog(providers: providers, loaded: !providers.isEmpty || modelsAnswered, answered: modelsAnswered, failed: modelsFailed),
                disabled: isSaving || !modelsAnswered,
                retry: { appState.onTasksRuntime(if: readsFarTasks) { await loadModels() } },
                onSelect: { draft.modelTag = $0 },
                reasoning: ModelChooserReasoning(
                    effort: draft.reasoning,
                    inheritTitle: AppLocalization.string("Profile default"),
                    disabled: isSaving,
                    set: { draft.reasoning = $0 }
                ),
                reasoningTitle: draft.reasoning.isEmpty ? nil : ReasoningEffortLevel.displayTitle(for: draft.reasoning),
                identifier: "cron.editor.model"
            )
            if modelsFailed {
                // The models listed stay up; Hermes didn't answer.
                ModelCatalogPlaceholder(state: .failed) { appState.onTasksRuntime(if: readsFarTasks) { await loadModels() } }
            }
            Text(AppLocalization.string("Each run uses this model and reasoning. Profile default follows the profile's, so a change there reaches this job too.", table: .tasks))
                .settingsCaption()
        }
    }

    private func loadModels() async {
        modelsRead += 1
        let asked = modelsRead
        let loaded = await appState.loadModelProviders()
        // A read asked since (the read again, Try Again) has the newer answer.
        guard asked == modelsRead else { return }
        if let loaded {
            providers = loaded
            modelsAnswered = true
        }
        modelsFailed = loaded == nil
    }

    private var deliverySection: some View {
        let choices = CronDeliveryTarget.choices(targets, keeping: draft.deliver, runsAgent: draft.runsAgent)
        let selected = choices.first { $0.id == draft.deliver }
        return ConduitSettingsSection(title: AppLocalization.string("Delivery"), symbol: "paperplane", tint: .green) {
            ConduitMenuPicker(
                value: draft.deliver,
                choices: choices.map { (id: $0.id, title: CronDeliveryTarget.title($0)) },
                onSelect: { draft.deliver = $0 }
            ) {
                Text(AppLocalization.string("Deliver to", table: .tasks)).foregroundStyle(.secondary)
            }
            if selected?.homeTargetSet == false {
                Text(AppLocalization.string("This platform has no home channel yet. Set one in Hermes, or the run is only saved.", table: .tasks))
                    .settingsCaption()
            } else {
                Text(AppLocalization.string("Each run is also saved as its own conversation.", table: .tasks))
                    .settingsCaption()
            }
        }
    }

    private var botChoiceSection: some View {
        CronBotChoiceSection(botActs: $botActs)
    }

    /// Script, run mode, change monitor, skills and continuity, folded away
    /// so the everyday form stays the same (#4095).
    private var advancedSection: some View {
        SettingsCard {
            SettingsFoldRow(
                title: AppLocalization.string("Advanced"),
                detail: advancedSummary,
                isOn: $showsAdvanced
            )
            if showsAdvanced {
                ConduitMenuPicker(
                    value: draft.runsAgent,
                    choices: [
                        (id: true, title: AppLocalization.string("Agent with a pre-run script", table: .tasks)),
                        (id: false, title: AppLocalization.string("Script only", table: .tasks))
                    ],
                    onSelect: {
                        draft.runsAgent = $0
                        draft.deliver = CronDeliveryTarget.deliver(draft.deliver, runsAgent: $0)
                    }
                ) {
                    Text(AppLocalization.string("Run")).foregroundStyle(.secondary)
                }
                TextField(AppLocalization.string("Script", table: .tasks), text: $draft.script)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("cron.editor.script")
                Text(AppLocalization.string("A file in Hermes' scripts folder. Its output is added to the prompt, or sent as the message when there's no agent.", table: .tasks))
                    .settingsCaption()
                if supportsAdvancedRun, draft.runsAgent {
                    monitorRows
                    Toggle(isOn: $draft.continuity) {
                        Text(AppLocalization.string("Use the previous run's output", table: .tasks))
                    }
                    Text(AppLocalization.string("Each run sees what the last one reported, so it can avoid repeats.", table: .tasks))
                        .settingsCaption()
                } else if !supportsAdvancedRun, draft.runsAgent {
                    Text(AppLocalization.string("Change monitors and using the previous run's output need Hermes 0.21.6 or later.", table: .tasks))
                        .settingsCaption()
                }
                if draft.runsAgent {
                    NavigationLink {
                        CronSkillsPicker(selection: $draft.skills, profile: appState.activeProfile)
                            .v2TabBarClearance()
                    } label: {
                        SettingsLinkRow(title: AppLocalization.string("Skills"), value: skillsSummary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("cron.editor.skills")
                }
            }
        }
    }

    private var monitorRows: some View {
        Group {
            ConduitMenuPicker(
                value: draft.monitorMode,
                choices: [
                    (id: CronMonitorMode.none, title: AppLocalization.string("None")),
                    (id: CronMonitorMode.script, title: AppLocalization.string("Script", table: .tasks)),
                    (id: CronMonitorMode.url, title: "URL")
                ],
                onSelect: { draft.monitorMode = $0 }
            ) {
                Text(AppLocalization.string("Change monitor", table: .tasks)).foregroundStyle(.secondary)
            }
            switch draft.monitorMode {
            case .none:
                EmptyView()
            case .script:
                TextField(AppLocalization.string("Script", table: .tasks), text: $draft.monitorScript)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("cron.editor.monitor-script")
                Text(AppLocalization.string("The monitor runs first, and the bot runs only when its output changes.", table: .tasks))
                    .settingsCaption()
            case .url:
                TextField(
                    text: $draft.monitorURL,
                    prompt: Text(verbatim: "https://example.com")
                ) {
                    Text(AppLocalization.string("Address"))
                }
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .accessibilityIdentifier("cron.editor.monitor-url")
                Text(AppLocalization.string("The monitor runs first, and the bot runs only when its output changes.", table: .tasks))
                    .settingsCaption()
            }
        }
    }

    private var advancedSummary: String? {
        if !draft.runsAgent { return AppLocalization.string("Script only", table: .tasks) }
        var parts: [String] = []
        if !draft.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(AppLocalization.string("Script", table: .tasks))
        }
        if !draft.skills.isEmpty { parts.append(AppLocalization.string("Skills")) }
        // What can hold the job back or carry into it is named, even folded.
        if draft.runsAgent, draft.monitorMode != .none { parts.append(AppLocalization.string("Monitor", table: .tasks)) }
        if draft.continuity { parts.append(AppLocalization.string("Continuity", table: .tasks)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var skillsSummary: String {
        draft.skills.isEmpty ? AppLocalization.string("None") : draft.skills.joined(separator: ", ")
    }

    private func seed() async {
        if !seeded {
            if let job = editedJob {
                draft = CronJobDraft(job: job)
                botActs = appState.cronJobLetsBotAct(job.id)
                originalBotActs = botActs
            }
            original = draft
            seeded = true
        }
        // Whether this Hermes keeps change monitors and continuity.
        supportsAdvancedRun = await appState.supportsCronAdvancedRun()
        // The list Hermes offers; without it the picker keeps Local and the
        // job's own target.
        // A list that couldn't be read still offers the Inbox where this
        // Hermes has answered that it has one.
        targets = (try? await appState.loadCronDeliveryTargets())
            ?? CronDeliveryTarget.whenInboxAnswers([], appState.inboxAvailability)
        // Whether this Hermes shows a Bot Chat job's report without a turn,
        // and the job's choice, when the Cron tab hasn't read them yet.
        if !appState.offersCronBotChatChoice, appState.supportsCronBotChatReports {
            await appState.refreshCronNotifications()
            if let job = editedJob, !botChoiceChanged {
                botActs = appState.cronJobLetsBotAct(job.id)
                originalBotActs = botActs
            }
        }
    }

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        error = nil
        let started = appState.onTasksRuntime(openedOn: openedOn) {
            defer { isSaving = false }
            do {
                let profile = appState.activeProfile
                var jobID: String?
                // What a saved job's later steps couldn't save. The job itself
                // is saved, so the sheet closes either way (a second Create
                // would make it twice) and the banner names each one.
                var failures: [String] = []
                if let job = editedJob {
                    try await appState.updateCronJob(job, updates: draft.updates(from: original))
                    jobID = job.id
                } else if let body = draft.createBody {
                    // Both from the form as it was asked to save: the Advanced
                    // rows stay editable while Hermes answers.
                    let followUp = draft.createFollowUpUpdates
                    let created = try await appState.createCronJob(body)
                    jobID = created?.id
                    // Hermes' create takes no reasoning or monitor; the new
                    // job gets both as one edit.
                    if let followUp {
                        do {
                            guard let created else { throw HermesError.invalidResponse }
                            try await appState.updateCronJob(created, updates: followUp)
                        } catch {
                            failures.append(AppLocalization.string("The job is saved, but not its advanced settings: \(UserFacingError.message(for: error))", table: .tasks))
                        }
                    }
                }
                // A new job just shows by default, so only "act" is sent for
                // it, which needs the id Hermes gave it.
                if offersBotChoice, editedJob == nil, botActs, jobID == nil {
                    failures.append(AppLocalization.string("The job is saved, but not whether the bot acts on it: \(HermesError.invalidResponse.localizedDescription)", table: .tasks))
                } else if offersBotChoice, let jobID, editedJob == nil ? botActs : botChoiceChanged {
                    do {
                        try await appState.setCronJobLetsBotAct(botActs, jobID: jobID, profile: profile)
                    } catch {
                        failures.append(AppLocalization.string("The job is saved, but not whether the bot acts on it: \(UserFacingError.message(for: error))", table: .tasks))
                    }
                }
                Haptics.mutationCompleted(failures.isEmpty)
                if !failures.isEmpty {
                    appState.errorMessage = failures.joined(separator: "\n")
                }
                dismiss()
            } catch {
                Haptics.mutationCompleted(false)
                self.error = UserFacingError.message(for: error)
            }
        }
        // Its far profile left Tasks: the sheet is closing, nothing saved.
        if !started { isSaving = false }
    }
}

extension CronDeliveryTarget {
    /// Whether a job's `deliver` names a Bot Chat (`bot-chat`, or
    /// `bot-chat:<profile>`), alone or among other targets.
    static func deliversToBotChat(_ deliver: String) -> Bool {
        deliver.split(separator: ",").contains { part in
            let token = part.trimmingCharacters(in: .whitespaces).lowercased()
            return token == "bot-chat" || token.hasPrefix("bot-chat:")
        }
    }

    /// A target's name in the pickers: Local and the blueprint's "origin"
    /// in words, a platform by the name Hermes gives it.
    static func title(_ target: CronDeliveryTarget) -> String {
        title(id: target.id, name: target.name)
    }

    static func title(id: String, name: String? = nil) -> String {
        switch id {
        case "local": return AppLocalization.string("Save only", table: .tasks)
        case "origin": return AppLocalization.string("Home channel", table: .tasks)
        case inboxID: return AppLocalization.string("Inbox")
        default:
            if let name, !name.isEmpty, name != id { return name }
            return id.prefix(1).uppercased() + id.dropFirst()
        }
    }

    /// A job's `deliver` for its detail sheet: Save only (also for a job
    /// Hermes sends no `deliver` for), Home channel and Inbox in words as
    /// the picker names them, any other target as Hermes holds it.
    static func title(deliver: String?) -> String {
        // No `deliver` from Hermes is its default, saved only: one name
        // for both, as the picker and the desktop's detail have.
        let deliver = deliver?.trimmingCharacters(in: .whitespaces) ?? ""
        return (deliver.isEmpty ? "local" : deliver).split(separator: ",").map { part in
            let token = part.trimmingCharacters(in: .whitespaces)
            return ["local", "origin", inboxID].contains(token.lowercased()) ? title(id: token.lowercased()) : token
        }.joined(separator: ", ")
    }

    /// The targets a sheet already holds once this Hermes answers that it
    /// has the Inbox: a first ask that failed while the sheet opened left
    /// it out, and the sheet reads its targets once. A sheet with none (its
    /// list couldn't be read, so its picker shows Save only alone) gains
    /// the Inbox after Save only.
    static func whenInboxAnswers(_ targets: [CronDeliveryTarget], _ availability: HermesInboxState.Availability) -> [CronDeliveryTarget] {
        guard availability == .available else { return targets }
        return withInbox(targets.isEmpty ? [CronDeliveryTarget(id: "local", name: "local")] : targets, available: true)
    }
}

/// The schedule part of the editor: how it repeats, its controls, and the
/// result in plain words.
private struct CronScheduleEditor: View {
    @Binding var schedule: CronScheduleDraft
    let zoneLabel: String?

    private var preview: String {
        guard let text = schedule.scheduleString else {
            return schedule.mode == .time
                ? AppLocalization.string("Pick at least one day.", table: .tasks)
                : AppLocalization.string("Not a schedule yet.", table: .tasks)
        }
        if let preview = schedule.previewSchedule,
           let words = CronScheduleText.describe(preview, zoneLabel: zoneLabel) {
            return words
        }
        return text
    }

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Schedule"), symbol: "calendar.badge.clock", tint: .orange) {
            Picker(AppLocalization.string("Repeats", table: .tasks), selection: $schedule.mode) {
                Text(AppLocalization.string("At a time", table: .tasks)).tag(CronScheduleDraft.Mode.time)
                Text(AppLocalization.string("Every…", table: .tasks)).tag(CronScheduleDraft.Mode.interval)
                Text(AppLocalization.string("Once", table: .tasks)).tag(CronScheduleDraft.Mode.once)
                Text(AppLocalization.string("Custom")).tag(CronScheduleDraft.Mode.custom)
            }
            .pickerStyle(.segmented)
            switch schedule.mode {
            case .time:
                DatePicker(AppLocalization.string("Time", table: .tasks), selection: timeBinding, displayedComponents: .hourAndMinute)
                CronWeekdayPicker(days: $schedule.days)
            case .interval:
                CronIntervalField(value: $schedule.intervalValue, spoken: preview)
                Picker(AppLocalization.string("Unit", table: .tasks), selection: $schedule.intervalUnit) {
                    Text(AppLocalization.string("Minutes", table: .tasks)).tag(CronScheduleDraft.IntervalUnit.minutes)
                    Text(AppLocalization.string("Hours", table: .tasks)).tag(CronScheduleDraft.IntervalUnit.hours)
                    Text(AppLocalization.string("Days", table: .tasks)).tag(CronScheduleDraft.IntervalUnit.days)
                }
                .pickerStyle(.segmented)
            case .once:
                // A run that already passed stays as it was instead of
                // clamping to now on the first touch.
                DatePicker(AppLocalization.string("Runs at", table: .tasks), selection: $schedule.runAt, in: min(schedule.runAt, Date())..., displayedComponents: [.date, .hourAndMinute])
            case .custom:
                TextField(AppLocalization.string("0 9 * * 1 or every monday 9am", table: .tasks), text: $schedule.custom)
                    .scaledFont(.callout.monospaced())
                    .textInputAutocapitalization(.never)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(preview)
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(schedule.scheduleString == nil ? Color.red : Color.conduitScheduled)
                if schedule.mode == .custom {
                    Text(AppLocalization.string("A cron expression, or a phrase Hermes reads, like every 2h or weekdays at 9am.", table: .tasks))
                } else if schedule.mode == .time, let zoneLabel {
                    Text(AppLocalization.string("Times are in \(zoneLabel), the profile's time zone.", table: .tasks))
                }
            }
        }
    }

    /// The time of day as a picker date: today at that wall-clock time.
    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(bySettingHour: schedule.hour, minute: schedule.minute, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                schedule.hour = parts.hour ?? schedule.hour
                schedule.minute = parts.minute ?? schedule.minute
            }
        )
    }
}

/// The interval's number: typed on the number pad or stepped with -/+.
/// Typing clamps into CronScheduleDraft.intervalRange as it goes, and the
/// field shows the clamped number once it loses focus.
private struct CronIntervalField: View {
    @Binding var value: Int
    /// The schedule in words, "Every 2 hours" rather than a bare "2".
    let spoken: String
    @State private var text = ""
    @FocusState private var focused: Bool
    @ScaledMetric(relativeTo: .body) private var fieldWidth: CGFloat = 80

    var body: some View {
        HStack {
            TextField(text: $text, prompt: nil) {
                Text(AppLocalization.string("Every…", table: .tasks))
            }
            .keyboardType(.numberPad)
            .multilineTextAlignment(.center)
            .monospacedDigit()
            .textFieldStyle(.roundedBorder)
            // Four digits (a job read in past the range) need no more, at
            // any text size, and the stepper keeps its room.
            .frame(width: min(fieldWidth, 150))
            .focused($focused)
            .accessibilityValue(Text(spoken))
            .accessibilityIdentifier("cron.editor.interval.field")
            Spacer()
            // A step shows its number in the field at once, even while the
            // field is focused on a seeded number past the range.
            Stepper(value: Binding(get: { value }, set: { value = $0; text = String($0) }), in: CronScheduleDraft.intervalRange) {
                Text(AppLocalization.string("Every…", table: .tasks))
            }
            .labelsHidden()
            .accessibilityValue(Text(spoken))
        }
        .keyboardDoneButton(isActive: focused) { focused = false }
        .onAppear { text = String(value) }
        .onChange(of: text) { _, typed in
            // The number shown for value (as seeded, even past the range)
            // is not an edit.
            guard typed != String(value) else { return }
            let digits = CronScheduleDraft.intervalDigits(typed)
            if digits != typed {
                text = digits
                return
            }
            if let typedValue = CronScheduleDraft.typedInterval(digits), typedValue != value {
                value = typedValue
            }
        }
        .onChange(of: value) { _, newValue in
            // A step, or the job loading in; while typing, a 0 that became
            // 1 stays as typed until the field is left.
            if !focused || CronScheduleDraft.typedInterval(text) != newValue {
                text = String(newValue)
            }
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { text = String(value) }
        }
    }
}

/// Seven day toggles in the locale's week order.
private struct CronWeekdayPicker: View {
    @Binding var days: Set<Int>

    var body: some View {
        let calendar = Calendar.current
        let symbols = calendar.veryShortWeekdaySymbols
        let names = calendar.weekdaySymbols
        let order = (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 }
        HStack(spacing: 6) {
            ForEach(order, id: \.self) { day in
                let isOn = days.contains(day)
                Button {
                    Haptics.selection()
                    if isOn { days.remove(day) } else { days.insert(day) }
                } label: {
                    Text(verbatim: symbols[day])
                        .scaledFont(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .foregroundStyle(isOn ? Color.white : Color.primary)
                        .background(isOn ? Color.conduitAccent : Color.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: names[day]))
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .padding(.vertical, 2)
    }
}

/// The job's attached skills: the profile's installed ones, folded by
/// category with a search (SkillFoldList), with any the job names that the
/// list doesn't (a skill since removed) kept as rows.
private struct CronSkillsPicker: View {
    @Binding var selection: [String]
    let profile: String
    @EnvironmentObject private var appState: AppState
    /// The profile may be another combined dashboard's Tasks shows.
    @Environment(\.readsFarTasks) private var readsFarTasks
    @State private var installed: [CapabilitySkill]?
    @State private var read = false
    /// The job's skills as the picker opened: a row stays to switch back on
    /// after it's turned off, even when the list doesn't have it.
    @State private var attached: [String]?
    /// The last read of the installed skills failed.
    @State private var failed = false
    @State private var loadInFlight = false
    @State private var query = ""

    private var choices: [String] {
        var seen = Set<String>()
        let listed = (installed ?? []).map(\.name)
        return (listed + (attached ?? []) + selection).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The choices as switches, on for the job's skills.
    private var rows: [BotCapability] {
        choices.map { BotCapability(name: $0, enabled: selection.contains($0)) }
    }

    var body: some View {
        SettingsDetailContainer {
            ConduitSettingsSection(title: AppLocalization.string("Skills"), symbol: "book", tint: .conduitAccent) {
                if !choices.isEmpty {
                    TextField(AppLocalization.string("Search skills"), text: $query)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                // A list that didn't load is asked about below; nothing to
                // filter from isn't a search that found none.
                if choices.isEmpty, installed != nil, !failed {
                    Text(AppLocalization.string("No skills installed."))
                        .foregroundStyle(.secondary)
                }
                // The list didn't load: the job's own skills still show, and
                // the installed ones are asked for again. While a read is in
                // flight, there is nothing to ask again for yet.
                if failed {
                    Button(AppLocalization.string("Try Again")) { appState.onTasksRuntime(if: readsFarTasks) { await load() } }
                }
                if !choices.isEmpty {
                    // Folded by category as Edit Bot's Skills page; a skill
                    // the list doesn't have (the job's own) goes under General.
                    SkillFoldList(rows: rows, details: installed, query: query) { name, on in
                        binding(name).wrappedValue = on
                    }
                }
            }
        }
        .navigationTitle(AppLocalization.string("Skills"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if installed == nil {
                installed = appState.readingTasksRuntime(if: readsFarTasks) { appState.keptBotSkillDetails(profile: profile) }
            }
            if attached == nil { attached = selection }
        }
        .task { await load() }
    }

    /// The profile's skills; a read that fails is asked again by Try Again
    /// or by reopening the picker.
    private func load() async {
        // Try Again tapped twice runs one read.
        guard !read, !loadInFlight else { return }
        loadInFlight = true
        failed = false
        defer { loadInFlight = false }
        let answer = await appState.actingOnTasksRuntime(if: readsFarTasks) {
            await appState.loadBotSkillDetails(profile: profile)
        }
        guard !Task.isCancelled else { return }
        if let answer { installed = answer }
        read = answer != nil
        failed = answer == nil
    }

    private func binding(_ name: String) -> Binding<Bool> {
        Binding(
            get: { selection.contains(name) },
            set: { isOn in
                if isOn {
                    if !selection.contains(name) { selection.append(name) }
                } else {
                    selection.removeAll { $0 == name }
                }
            }
        )
    }
}

// MARK: - Blueprints

/// Hermes' ready-made jobs. Picking one asks for its few blanks; Create
/// makes the job on Hermes and hands it back, so the list can open it.
struct CronBlueprintGallerySheet: View {
    let onCreated: (CronJob?) -> Void
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @State private var blueprints: [CronBlueprint] = []
    /// Held in an object the pushed form observes: a form opened before
    /// the targets arrived kept the empty list it was made with.
    @StateObject private var delivery = CronDeliveryTargetList()
    /// Opened from V2's Tasks: the job is the profile's Tasks shows, maybe
    /// another combined dashboard's in place (`AppState.tasksScope`).
    @Environment(\.readsFarTasks) private var readsFarTasks
    /// The far profile it opened on, if any; it closes when that ends.
    @State private var openedOn: ChatsFarProfileFocus?
    @State private var loading = true
    @State private var loadInFlight = false
    @State private var error: String?

    private var categories: [String] {
        var seen = Set<String>()
        return blueprints.map(\.category).filter { seen.insert($0).inserted }
    }

    var body: some View {
        appState.readingTasksRuntime(if: readsFarTasks) { gallery }
            .closesWhenTasksFarProfileEnds($openedOn)
    }

    private var gallery: some View {
        NavigationStack {
            Group {
                if loading && blueprints.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error, blueprints.isEmpty {
                    ContentUnavailableView {
                        Label(AppLocalization.string("Couldn’t load blueprints", table: .tasks), systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button(AppLocalization.string("Try Again")) { appState.onTasksRuntime(if: readsFarTasks) { await load() } }
                            .buttonStyle(.settings)
                    }
                } else if blueprints.isEmpty {
                    ContentUnavailableView(
                        AppLocalization.string("No blueprints", table: .tasks),
                        systemImage: "square.grid.2x2",
                        description: Text(AppLocalization.string("This Hermes doesn't offer any ready-made jobs.", table: .tasks))
                    )
                } else {
                    SettingsDetailContainer {
                        ForEach(categories, id: \.self) { category in
                            ConduitSettingsSection(
                                title: category.isEmpty ? AppLocalization.string("Blueprints", table: .tasks) : category.prefix(1).uppercased() + category.dropFirst(),
                                symbol: "square.grid.2x2",
                                tint: .conduitAccent
                            ) {
                                ForEach(blueprints.filter { $0.category == category }) { blueprint in
                                    NavigationLink {
                                        CronBlueprintForm(blueprint: blueprint, delivery: delivery) { job in
                                            onCreated(job)
                                            dismiss()
                                        }
                                    } label: {
                                        HStack {
                                            blueprintRow(blueprint)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            SettingsChevron()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
            .tint(.conduitAccent)
            .navigationTitle(AppLocalization.string("Blueprints", table: .tasks))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
            }
        }
        .task { await appState.actingOnTasksRuntime(if: readsFarTasks) { await load() } }
        .onChange(of: appState.inboxAvailability) { _, availability in
            delivery.targets = CronDeliveryTarget.whenInboxAnswers(delivery.targets, availability)
        }
    }

    private func blueprintRow(_ blueprint: CronBlueprint) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: blueprint.title)
                .scaledFont(.body.weight(.semibold))
            if !blueprint.summary.isEmpty {
                Text(verbatim: blueprint.summary)
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !blueprint.scheduleText.isEmpty {
                Label {
                    Text(verbatim: blueprint.scheduleText)
                } icon: {
                    Image(systemName: "clock")
                }
                .scaledFont(.footnote)
                .foregroundStyle(Color.conduitScheduled)
            }
        }
        .padding(.vertical, 2)
    }

    private func load() async {
        // Try Again tapped twice runs one load.
        guard !loadInFlight else { return }
        loadInFlight = true
        loading = true
        error = nil
        defer {
            loading = false
            loadInFlight = false
        }
        do {
            blueprints = try await appState.loadCronBlueprints()
            // Only widens the delivery choices; the blueprint's own stay.
            delivery.targets = (try? await appState.loadCronDeliveryTargets())
                ?? CronDeliveryTarget.whenInboxAnswers([], appState.inboxAvailability)
            // Whether a blueprint delivered to a Bot Chat offers "When it
            // runs", when the Cron tab hasn't read it yet.
            if !appState.offersCronBotChatChoice, appState.supportsCronBotChatReports {
                await appState.refreshCronNotifications()
            }
        } catch {
            self.error = UserFacingError.message(for: error)
        }
    }
}

/// A Bot Chat job's "When it runs": Just show it (no turn, the default)
/// or Let the bot act on it (Hermes' turn). The editor's and a
/// blueprint's.
struct CronBotChoiceSection: View {
    @Binding var botActs: Bool

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("When it runs", table: .tasks), symbol: "person.crop.circle.badge.checkmark", tint: .purple) {
            Picker(AppLocalization.string("When it runs", table: .tasks), selection: $botActs) {
                Text(AppLocalization.string("Just show it", table: .tasks)).tag(false)
                Text(AppLocalization.string("Let the bot act on it", table: .tasks)).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(botActs
                 ? AppLocalization.string("The bot reads each report, acts on what needs it and answers in its Bot Chat. Each run costs a reply from its model.", table: .tasks)
                 : AppLocalization.string("Each report shows in the bot's Bot Chat as it is, with no reply. The bot sees it the next time you write.", table: .tasks))
                .settingsCaption()
        }
    }
}

/// The delivery targets the blueprint gallery read, shared with the form
/// it pushes so the form follows a list that arrives, or gains the Inbox,
/// after it opened.
@MainActor
final class CronDeliveryTargetList: ObservableObject {
    @Published var targets: [CronDeliveryTarget] = []
}

/// One blueprint's blanks, filled and sent to Hermes, which writes the
/// job's prompt and schedule from them.
private struct CronBlueprintForm: View {
    let blueprint: CronBlueprint
    @ObservedObject var delivery: CronDeliveryTargetList
    private var targets: [CronDeliveryTarget] { delivery.targets }
    let onCreated: (CronJob?) -> Void
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @State private var values: [String: String] = [:]
    @State private var isSaving = false
    @State private var error: String?
    /// "Let the bot act on it", for a blueprint delivered to a Bot Chat.
    @State private var botActs = false
    /// Opened from V2's Tasks: the job is the profile's Tasks shows, maybe
    /// another combined dashboard's in place (`AppState.tasksScope`).
    @Environment(\.readsFarTasks) private var readsFarTasks
    /// The far profile it opened on, if any: its Create goes there or nowhere.
    @State private var openedOn: ChatsFarProfileFocus?

    /// A Bot Chat delivery offers "When it runs", as the editor does.
    private var offersBotChoice: Bool {
        appState.offersCronBotChatChoice && CronDeliveryTarget.deliversToBotChat(values["deliver"] ?? "")
    }

    init(blueprint: CronBlueprint, delivery: CronDeliveryTargetList, onCreated: @escaping (CronJob?) -> Void) {
        self.blueprint = blueprint
        self.delivery = delivery
        self.onCreated = onCreated
        _values = State(initialValue: blueprint.defaultValues)
    }

    var body: some View {
        appState.readingTasksRuntime(if: readsFarTasks) { form }
            .closesWhenTasksFarProfileEnds($openedOn)
    }

    private var form: some View {
        SettingsDetailContainer {
            if !blueprint.summary.isEmpty {
                Text(verbatim: blueprint.summary)
                    .scaledFont(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            if let error, !error.isEmpty {
                Text(error)
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            SettingsCard {
                ForEach(blueprint.fields) { field in
                    control(field)
                    if !field.help.isEmpty {
                        Text(verbatim: field.help)
                            .settingsCaption()
                    }
                }
            }
            if offersBotChoice {
                CronBotChoiceSection(botActs: $botActs)
            }
        }
        .navigationTitle(Text(verbatim: blueprint.title))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isSaving)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isSaving {
                    ProgressView()
                } else {
                    Button(AppLocalization.string("Create")) { create() }
                }
            }
        }
    }

    private func binding(_ field: CronBlueprint.Field) -> Binding<String> {
        Binding(
            get: { values[field.name] ?? "" },
            set: { values[field.name] = $0 }
        )
    }

    @ViewBuilder
    private func control(_ field: CronBlueprint.Field) -> some View {
        switch field.kind {
        case .time:
            DatePicker(
                field.label,
                selection: Binding(
                    get: {
                        let clock = CronBlueprint.clock(values[field.name] ?? "") ?? (hour: 8, minute: 0)
                        return Calendar.current.date(bySettingHour: clock.hour, minute: clock.minute, second: 0, of: Date()) ?? Date()
                    },
                    set: { date in
                        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                        values[field.name] = CronBlueprint.clockText(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
                    }
                ),
                displayedComponents: .hourAndMinute
            )
        case .weekdays, .choice:
            ConduitMenuPicker(
                value: values[field.name] ?? "",
                choices: (field.optional ? [(id: "", title: AppLocalization.string("None"))] : [])
                    + options(field).map { (id: $0, title: optionTitle($0, field: field)) },
                onSelect: { values[field.name] = $0 }
            ) {
                Text(verbatim: field.label).foregroundStyle(.secondary)
            }
        case .text:
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: field.label)
                    .scaledFont(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField(field.label, text: binding(field), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...6)
            }
        }
    }

    /// A field's choices; the delivery field lists this Hermes' platforms,
    /// and a value that isn't listed stays selectable.
    private func options(_ field: CronBlueprint.Field) -> [String] {
        var options = field.options
        if field.name == "deliver" {
            for target in targets where !options.contains(target.id) {
                options.append(target.id)
            }
        }
        if let current = values[field.name], !current.isEmpty, !options.contains(current) {
            options.append(current)
        }
        return options
    }

    private func optionTitle(_ option: String, field: CronBlueprint.Field) -> String {
        if field.kind == .weekdays {
            switch option {
            case "everyday": return AppLocalization.string("Every day", table: .tasks)
            case "weekdays": return AppLocalization.string("Weekdays", table: .tasks)
            case "weekends": return AppLocalization.string("Weekends", table: .tasks)
            default: return option
            }
        }
        if field.name == "deliver" {
            return CronDeliveryTarget.title(id: option, name: targets.first { $0.id == option }?.name)
        }
        return option
    }

    private func create() {
        guard !isSaving else { return }
        isSaving = true
        error = nil
        let started = appState.onTasksRuntime(openedOn: openedOn) {
            defer { isSaving = false }
            do {
                let profile = appState.activeProfile
                let acts = offersBotChoice && botActs
                let job = try await appState.instantiateCronBlueprint(blueprint, values: values)
                // A new job just shows by default, so only "act" is sent.
                if acts {
                    do {
                        guard let id = job?.id else { throw HermesError.invalidResponse }
                        try await appState.setCronJobLetsBotAct(true, jobID: id, profile: profile)
                    } catch {
                        // The job is made, so the form closes (a second
                        // Create would make it twice); the banner says what wasn't.
                        Haptics.mutationCompleted(false)
                        appState.errorMessage = AppLocalization.string("The job is saved, but not whether the bot acts on it: \(UserFacingError.message(for: error))", table: .tasks)
                        onCreated(job)
                        return
                    }
                }
                Haptics.mutationCompleted(true)
                onCreated(job)
            } catch {
                Haptics.mutationCompleted(false)
                self.error = UserFacingError.message(for: error)
            }
        }
        // Its far profile left Tasks: the sheet is closing, nothing made.
        if !started { isSaving = false }
    }
}
