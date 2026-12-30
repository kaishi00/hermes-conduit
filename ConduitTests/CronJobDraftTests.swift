//
//  CronJobDraftTests.swift
//  Conduit
//
//  The scheduled-job editor's form (#819): a job's schedule read into the
//  editor's shapes and written back as Hermes reads it, an edit sending only
//  what changed, and the blueprint catalog as the server serves it.
//

import XCTest
@testable import Conduit

extension CronScheduleTextTests {
    private func draft(_ schedule: CronSchedule) -> CronScheduleDraft {
        CronScheduleDraft(schedule: schedule, display: nil)
    }

    // MARK: Schedule shapes

    func testATimeOfDayScheduleRoundTrips() {
        let weekdays = draft(CronSchedule(expr: "0 8 * * 1-5", kind: "cron"))
        XCTAssertEqual(weekdays.mode, .time)
        XCTAssertEqual(weekdays.hour, 8)
        XCTAssertEqual(weekdays.minute, 0)
        XCTAssertEqual(weekdays.days, CronScheduleDraft.weekdays)
        XCTAssertEqual(weekdays.scheduleString, "0 8 * * 1-5")

        let daily = draft(CronSchedule(expr: "30 7 * * *", kind: "cron"))
        XCTAssertEqual(daily.days, CronScheduleDraft.everyDay)
        XCTAssertEqual(daily.scheduleString, "30 7 * * *")

        var chosen = daily
        chosen.days = [3, 1]
        XCTAssertEqual(chosen.scheduleString, "30 7 * * 1,3")
        chosen.days = []
        XCTAssertNil(chosen.scheduleString, "no day picked is not a schedule")
    }

    func testIntervalsPickTheLargestWholeUnit() {
        XCTAssertEqual(draft(CronSchedule(kind: "interval", minutes: 120)).scheduleString, "every 2h")
        XCTAssertEqual(draft(CronSchedule(kind: "interval", minutes: 90)).scheduleString, "every 90m")
        XCTAssertEqual(draft(CronSchedule(kind: "interval", minutes: 2_880)).scheduleString, "every 2d")

        var schedule = CronScheduleDraft()
        schedule.mode = .interval
        schedule.intervalValue = 2
        schedule.intervalUnit = .hours
        let preview = schedule.previewSchedule.flatMap { CronScheduleText.describe($0, zoneLabel: nil, locale: Locale(identifier: "en_US")) }
        XCTAssertEqual(preview, "Every 2 hours")

        // A typed number, clamped into the stepper's range.
        XCTAssertEqual(CronScheduleDraft.typedInterval("45"), 45)
        XCTAssertEqual(CronScheduleDraft.typedInterval("007"), 7)
        XCTAssertEqual(CronScheduleDraft.typedInterval("0"), 1)
        XCTAssertEqual(CronScheduleDraft.typedInterval("5000"), 999)
        XCTAssertEqual(CronScheduleDraft.typedInterval("99999999999999999999999"), 999)
        XCTAssertEqual(CronScheduleDraft.typedInterval("1 2"), 12)
        XCTAssertEqual(CronScheduleDraft.typedInterval("٤٥"), 45, "a localized number pad's digits")
        XCTAssertNil(CronScheduleDraft.typedInterval(""), "a cleared field is no number yet")
    }

    func testAOneShotKeepsItsInstant() throws {
        let once = draft(CronSchedule(kind: "once", runAt: "2026-10-21T09:00:00+00:00"))
        XCTAssertEqual(once.mode, .once)
        let sent = try XCTUnwrap(once.scheduleString)
        XCTAssertTrue(sent.contains("T"), "Hermes reads a timestamp by its T")
        XCTAssertEqual(CronScheduleText.parseDate(sent), CronScheduleText.parseDate("2026-10-21T09:00:00Z"))
    }

    func testOtherSchedulesStayAsTyped() {
        let monthly = draft(CronSchedule(expr: "0 9 1 * *", kind: "cron"))
        XCTAssertEqual(monthly.mode, .custom)
        XCTAssertEqual(monthly.scheduleString, "0 9 1 * *")

        let olderHermes = CronScheduleDraft(schedule: nil, display: "15 6 * * 0,6")
        XCTAssertEqual(olderHermes.mode, .time)
        XCTAssertEqual(olderHermes.days, CronScheduleDraft.weekends)

        var typed = CronScheduleDraft()
        typed.mode = .custom
        typed.custom = "  "
        XCTAssertNil(typed.scheduleString)
        typed.custom = " every monday 9am "
        XCTAssertEqual(typed.scheduleString, "every monday 9am")
    }

    // MARK: Create and edit

    func testANewJobNeedsAPromptAndASchedule() throws {
        var form = CronJobDraft()
        XCTAssertNil(form.createBody)
        form.prompt = "  Summarize my inbox "
        form.name = " Inbox "
        let body = try XCTUnwrap(form.createBody)
        XCTAssertEqual(body["prompt"] as? String, "Summarize my inbox")
        XCTAssertEqual(body["name"] as? String, "Inbox")
        XCTAssertEqual(body["schedule"] as? String, "0 8 * * *")
        XCTAssertEqual(body["deliver"] as? String, "local")
    }

    func testAnEditSendsOnlyWhatChanged() {
        let job = CronJob(
            deliver: "telegram",
            enabled: true,
            id: "abc",
            name: "Brief",
            prompt: "Morning brief",
            schedule: CronSchedule(expr: "0 8 * * 1-5", kind: "cron")
        )
        let original = CronJobDraft(job: job)
        var edited = original
        XCTAssertTrue(edited.updates(from: original).isEmpty)

        edited.name = "Brief "
        XCTAssertTrue(edited.updates(from: original).isEmpty, "unchanged once trimmed")

        edited.schedule.hour = 9
        edited.deliver = "local"
        let updates = edited.updates(from: original)
        XCTAssertEqual(Set(updates.keys), ["schedule", "deliver"])
        XCTAssertEqual(updates["schedule"] as? String, "0 9 * * 1-5")
    }

    func testAScriptJobCanSaveWithoutAPrompt() {
        let job = CronJob(
            enabled: true,
            id: "s",
            noAgent: true,
            schedule: CronSchedule(kind: "interval", minutes: 30),
            script: "watchdog.sh"
        )
        XCTAssertTrue(CronJobDraft(job: job).canSave)
        let skillsOnly = CronJob(
            enabled: true,
            id: "k",
            schedule: CronSchedule(kind: "interval", minutes: 30),
            skills: ["mail"]
        )
        XCTAssertTrue(CronJobDraft(job: skillsOnly).canSave, "a skill can stand in for the prompt")
        XCTAssertFalse(CronJobDraft(job: CronJob(enabled: true, id: "p", schedule: CronSchedule(kind: "interval", minutes: 30))).canSave)
    }

    // MARK: Script, monitor, skills and continuity

    func testAScriptJobCarriesItsRunModeMonitorAndSkills() {
        let job = CronJob(
            enabled: true,
            id: "s",
            prompt: "Brief",
            schedule: CronSchedule(kind: "interval", minutes: 30),
            script: "check-inbox.sh",
            skills: ["mail", "notes"],
            contextFrom: ["self", "upstream"],
            monitorScript: "watch.sh"
        )
        let draft = CronJobDraft(job: job)
        XCTAssertEqual(draft.script, "check-inbox.sh")
        XCTAssertTrue(draft.runsAgent)
        XCTAssertEqual(draft.skills, ["mail", "notes"])
        XCTAssertEqual(draft.contextFrom, ["upstream"], "continuity isn't an ordinary ref")
        XCTAssertTrue(draft.continuity)
        XCTAssertEqual(draft.monitorMode, .script)
        XCTAssertEqual(draft.monitorScript, "watch.sh")
        XCTAssertTrue(draft.updates(from: draft).isEmpty)
    }

    func testANewJobSendsItsScriptSkillsAndContinuity() throws {
        var form = CronJobDraft()
        form.prompt = "Summarize the feed"
        form.script = "check.sh"
        form.skills = ["blogwatcher"]
        form.continuity = true
        form.contextFrom = ["upstream"]
        let body = try XCTUnwrap(form.createBody)
        XCTAssertEqual(body["script"] as? String, "check.sh")
        XCTAssertNil(body["no_agent"])
        XCTAssertEqual(body["skills"] as? [String], ["blogwatcher"])
        XCTAssertEqual(body["context_from"] as? [String], ["upstream", "self"])
        XCTAssertNil(body["monitor_script"], "Hermes' create takes no monitor")
        XCTAssertNil(body["reasoning_effort"], "Hermes' create takes no reasoning")

        form.monitorMode = .url
        form.monitorURL = "https://example.com/feed"
        form.reasoning = "low"
        let followUp = try XCTUnwrap(form.createFollowUpUpdates)
        XCTAssertEqual(followUp["monitor_url"] as? String, "https://example.com/feed")
        XCTAssertNil(followUp["monitor_script"])
        XCTAssertEqual(followUp["reasoning_effort"] as? String, "low")
    }

    func testAScriptOnlyJobNeedsItsScript() throws {
        var form = CronJobDraft()
        form.runsAgent = false
        XCTAssertFalse(form.canSave, "no agent and no script has nothing to run")
        form.prompt = "Ignored"
        XCTAssertFalse(form.canSave, "the prompt doesn't stand in for the script")
        form.script = " watchdog.sh "
        XCTAssertTrue(form.canSave)
        let body = try XCTUnwrap(form.createBody)
        XCTAssertEqual(body["no_agent"] as? Bool, true)
        XCTAssertEqual(body["script"] as? String, "watchdog.sh")
    }

    func testAnEditSendsOnlyTheChangedAdvancedFields() throws {
        let job = CronJob(
            enabled: true,
            id: "e",
            prompt: "Brief",
            schedule: CronSchedule(kind: "interval", minutes: 60),
            script: "check.sh",
            skills: ["mail"],
            contextFrom: ["self", "upstream"],
            monitorURL: "https://example.com/feed"
        )
        let original = CronJobDraft(job: job)

        var edited = original
        edited.prompt = "A better brief"
        XCTAssertEqual(Set(edited.updates(from: original).keys), ["prompt"], "a prompt-only edit keeps advanced settings")

        edited = original
        edited.continuity = false
        XCTAssertEqual(edited.updates(from: original)["context_from"] as? [String], ["upstream"])

        edited = original
        edited.skills = []
        XCTAssertEqual(edited.updates(from: original)["skills"] as? [String], [])

        edited = original
        edited.monitorMode = .none
        let cleared = edited.updates(from: original)
        XCTAssertEqual(cleared["monitor_script"] as? String, "")
        XCTAssertEqual(cleared["monitor_url"] as? String, "")

        edited = original
        edited.runsAgent = false
        let stopped = edited.updates(from: original)
        XCTAssertEqual(stopped["no_agent"] as? Bool, true)
        XCTAssertEqual(stopped["monitor_script"] as? String, "")
        XCTAssertEqual(stopped["monitor_url"] as? String, "", "a script-only job can't keep a monitor")
    }

    func testTheAdvancedFieldsNeedHermes0216() {
        XCTAssertTrue(AppState.cronVersionAtLeast("0.21.6", minimum: "0.21.6"))
        XCTAssertTrue(AppState.cronVersionAtLeast("0.23.6+canary.20261206", minimum: "0.21.6"))
        XCTAssertTrue(AppState.cronVersionAtLeast("1.0", minimum: "0.21.6"))
        XCTAssertFalse(AppState.cronVersionAtLeast("0.21.5", minimum: "0.21.6"))
        XCTAssertFalse(AppState.cronVersionAtLeast(nil, minimum: "0.21.6"))
        XCTAssertFalse(AppState.cronVersionAtLeast("dev", minimum: "0.21.6"))
    }

    // MARK: Model and reasoning

    func testAJobsModelAndReasoningAreReadAndOnlyChangesSent() throws {
        let job = CronJob(
            enabled: true,
            id: "m",
            prompt: "Brief",
            schedule: CronSchedule(kind: "interval", minutes: 60),
            model: "claude-sonnet",
            provider: "anthropic",
            baseURL: "https://old.example/v1",
            reasoningEffort: " High "
        )
        let original = CronJobDraft(job: job)
        XCTAssertEqual(original.modelTag, VoiceJobModelSettingsSection.tag(provider: "anthropic", model: "claude-sonnet"))
        XCTAssertEqual(original.reasoning, "high")
        XCTAssertTrue(original.updates(from: original).isEmpty)

        var edited = original
        edited.modelTag = VoiceJobModelSettingsSection.tag(provider: "openai", model: "gpt-5")
        var updates = edited.updates(from: original)
        XCTAssertEqual(Set(updates.keys), ["model", "provider", "base_url"])
        XCTAssertEqual(updates["model"] as? String, "gpt-5")
        XCTAssertEqual(updates["provider"] as? String, "openai")
        XCTAssertEqual(updates["base_url"] as? String, "", "the old provider's endpoint is cleared")

        edited.modelTag = ""
        edited.reasoning = ""
        updates = edited.updates(from: original)
        XCTAssertEqual(updates["model"] as? String, "", "Profile default clears the pin")
        XCTAssertEqual(updates["provider"] as? String, "")
        XCTAssertEqual(updates["reasoning_effort"] as? String, "", "empty follows the profile's reasoning")

        let script = CronJob(enabled: true, id: "s", noAgent: true, schedule: CronSchedule(kind: "interval", minutes: 30))
        XCTAssertFalse(CronJobDraft(job: script).runsAgent)
        XCTAssertNil(script.modelSummary(in: []), "a job without an agent has no model")
    }

    func testANewJobsModelGoesInTheBodyAndItsReasoningFollows() throws {
        var form = CronJobDraft()
        form.prompt = "Inbox"
        var body = try XCTUnwrap(form.createBody)
        XCTAssertNil(body["model"], "the profile's model sends nothing")
        XCTAssertNil(form.createFollowUpUpdates)

        form.modelTag = VoiceJobModelSettingsSection.tag(provider: "openai", model: "gpt-5")
        form.reasoning = "low"
        body = try XCTUnwrap(form.createBody)
        XCTAssertEqual(body["model"] as? String, "gpt-5")
        XCTAssertEqual(body["provider"] as? String, "openai")
        XCTAssertNil(body["reasoning_effort"], "Hermes' create takes no reasoning")
        XCTAssertEqual(form.createFollowUpUpdates?["reasoning_effort"] as? String, "low")
    }

    func testAJobSaysWhichModelItRunsOn() {
        let providers = [ProviderInfo(name: "openai", models: [ModelInfo(id: "gpt-5", label: "GPT-5", reasoningCapable: true)], displayName: "OpenAI")]
        let pinned = CronJob(enabled: true, id: "p", model: "gpt-5", provider: "openai", reasoningEffort: "high")
        XCTAssertTrue(pinned.pinsModel)
        XCTAssertEqual(pinned.modelSummary(in: providers), "GPT-5 · \(ReasoningEffortLevel.high.title)")
        // Two of one name show their ids, unless the other is hidden on the dashboard the job is on.
        let twins = [ProviderInfo(name: "openai", models: providers[0].models + [ModelInfo(id: "gpt-5-fast", label: "GPT-5", reasoningCapable: true)])]
        let visibility = ModelVisibility(hiddenModels: [ModelVisibility.key(provider: "openai", model: "gpt-5-fast")])
        XCTAssertEqual(pinned.modelSummary(in: twins), "gpt-5 · \(ReasoningEffortLevel.high.title)")
        XCTAssertEqual(pinned.modelSummary(in: twins, hiding: visibility), "GPT-5 · \(ReasoningEffortLevel.high.title)")
        XCTAssertEqual(pinned.modelSummary(in: providers, withProvider: true), "GPT-5 · OpenAI · \(ReasoningEffortLevel.high.title)")

        let unlisted = CronJob(enabled: true, id: "u", model: "old-model", provider: "openai")
        XCTAssertEqual(unlisted.modelSummary(in: []), "old-model", "a pick the catalog doesn't list shows as saved")

        let reasoningOnly = CronJob(enabled: true, id: "r", reasoningEffort: "none")
        XCTAssertTrue(reasoningOnly.pinsModel)
        XCTAssertEqual(reasoningOnly.modelSummary(in: providers), AppLocalization.string("Profile default") + " · " + ReasoningEffortLevel.off.title)

        let plain = CronJob(enabled: true, id: "d", model: " ", provider: "")
        XCTAssertFalse(plain.pinsModel)
        XCTAssertEqual(plain.modelSummary(in: providers), AppLocalization.string("Profile default"))
    }

    // MARK: Server catalogs

    func testBlueprintsDecodeAsTheServerSendsThem() throws {
        let raw: [String: Any] = [
            "key": "custom-reminder",
            "title": "Custom reminder",
            "description": "A nudge at a time you pick.",
            "category": "productivity",
            "scheduleHuman": "everyday at 14:00",
            "fields": [
                ["name": "what", "type": "text", "label": "Remind me to…", "default": "stretch", "options": [], "optional": false, "help": ""],
                ["name": "time", "type": "time", "label": "What time?", "default": "14:00", "options": []],
                ["name": "recurrence", "type": "weekdays", "label": "Repeat on", "default": "everyday", "options": ["everyday", "weekdays", "weekends"]],
                ["name": "count", "type": "enum", "label": "How many?", "default": 3, "options": [1, 3, 5], "optional": true],
                ["name": "future", "type": "slider", "label": "Unknown kind"]
            ]
        ]
        let blueprint = try XCTUnwrap(CronBlueprint(raw))
        XCTAssertEqual(blueprint.fields.map(\.name), ["what", "time", "recurrence", "count"], "a field kind Conduit can't show is left out")
        XCTAssertEqual(blueprint.fields[3].options, ["1", "3", "5"])
        XCTAssertEqual(blueprint.defaultValues["count"], "3")

        var values = blueprint.defaultValues
        values["what"] = "  "
        values["count"] = ""
        let sent = CronBlueprint.instantiateValues(values, fields: blueprint.fields)
        XCTAssertEqual(sent, ["time": "14:00", "recurrence": "everyday"], "blanks stay unset so Hermes names what's missing")

        XCTAssertNil(CronBlueprint(["title": "No key"]))
        XCTAssertEqual(CronBlueprint.clock("07:05")?.hour, 7)
        XCTAssertNil(CronBlueprint.clock("25:00"))
        XCTAssertEqual(CronBlueprint.clockText(hour: 7, minute: 5), "07:05")
    }

    func testBlueprintKeepsTheFirstOfARepeatedFieldName() throws {
        let raw: [String: Any] = [
            "key": "double-time",
            "title": "Double time",
            "fields": [
                ["name": "time", "type": "time", "label": "What time?", "default": "08:00", "options": []],
                ["name": "time", "type": "time", "label": "Or this time?", "default": "09:00", "options": []]
            ]
        ]
        let blueprint = try XCTUnwrap(CronBlueprint(raw))
        XCTAssertEqual(blueprint.fields.map(\.name), ["time"])
        XCTAssertEqual(blueprint.defaultValues, ["time": "08:00"], "the first one wins, and reading defaults doesn't trap")
    }

    func testDeliveryChoicesKeepTheJobsOwnTarget() {
        let targets = [
            CronDeliveryTarget(["id": "local", "name": "Local (save only)", "home_target_set": true]),
            CronDeliveryTarget(["id": "telegram", "name": "Telegram", "home_target_set": false])
        ].compactMap { $0 }
        XCTAssertEqual(targets.map(\.homeTargetSet), [true, false])
        XCTAssertEqual(CronDeliveryTarget.choices(targets, keeping: "telegram").map(\.id), ["local", "telegram"])
        XCTAssertEqual(CronDeliveryTarget.choices(targets, keeping: "discord:123").map(\.id), ["local", "telegram", "discord:123"])
        XCTAssertEqual(CronDeliveryTarget.choices([], keeping: "local").map(\.id), ["local"])
    }

    /// Hermes 1.0 files a run into the Inbox on `deliver: inbox`, but its
    /// delivery-targets route doesn't list it: the editor adds it.
    func testDeliveryChoicesOfferTheInboxWhereHermesHasOne() {
        let targets = [
            CronDeliveryTarget(id: "local", name: "Local (save only)"),
            CronDeliveryTarget(id: "telegram", name: "Telegram")
        ]
        XCTAssertEqual(CronDeliveryTarget.withInbox(targets, available: true).map(\.id), ["local", "inbox", "telegram"])
        XCTAssertEqual(CronDeliveryTarget.withInbox(targets, available: false).map(\.id), ["local", "telegram"])
        // A Hermes that lists it itself keeps its own row, once.
        let listed = targets + [CronDeliveryTarget(id: "inbox", name: "Inbox")]
        XCTAssertEqual(CronDeliveryTarget.withInbox(listed, available: true), listed)
        XCTAssertEqual(CronDeliveryTarget.withInbox([], available: true).map(\.id), ["inbox"])
        // Without a Save only row to follow, it goes last.
        XCTAssertEqual(CronDeliveryTarget.withInbox([CronDeliveryTarget(id: "telegram", name: "Telegram")], available: true).map(\.id), ["telegram", "inbox"])
        // A sheet that opened before Hermes answered gains it once it does.
        XCTAssertEqual(CronDeliveryTarget.whenInboxAnswers(targets, .available).map(\.id), ["local", "inbox", "telegram"])
        XCTAssertEqual(CronDeliveryTarget.whenInboxAnswers(targets, .unsupported), targets)
        // A sheet whose list couldn't be read shows Save only alone, and
        // gains the Inbox after it (issue 4254).
        XCTAssertEqual(CronDeliveryTarget.whenInboxAnswers([], .available).map(\.id), ["local", "inbox"])
        XCTAssertEqual(CronDeliveryTarget.whenInboxAnswers([], .unsupported), [])
        XCTAssertEqual(CronDeliveryTarget.whenInboxAnswers([], .unknown), [])
        XCTAssertEqual(
            CronDeliveryTarget.choices(CronDeliveryTarget.whenInboxAnswers([], .available), keeping: "telegram").map(\.id),
            ["local", "inbox", "telegram"]
        )
        // The job's detail names it as the picker does.
        XCTAssertEqual(CronDeliveryTarget.title(deliver: "inbox"), AppLocalization.string("Inbox"))
        // A job Hermes sends no `deliver` for is saved only, by that name.
        let saveOnly = AppLocalization.string("Save only", table: .tasks)
        XCTAssertEqual(CronDeliveryTarget.title(deliver: "local"), saveOnly)
        XCTAssertEqual(CronDeliveryTarget.title(deliver: nil), saveOnly)
        XCTAssertEqual(CronDeliveryTarget.title(deliver: " "), saveOnly)
        XCTAssertEqual(CronDeliveryTarget.title(deliver: "inbox, bot-chat:nahida"), AppLocalization.string("Inbox") + ", bot-chat:nahida")
        XCTAssertEqual(CronDeliveryTarget.title(deliver: "telegram"), "telegram")
        XCTAssertEqual(CronDeliveryTarget.title(id: "inbox"), AppLocalization.string("Inbox"))
    }

    /// A script-only job writes no run session for the Inbox to file.
    func testAScriptOnlyJobIsNotOfferedTheInbox() {
        let targets = CronDeliveryTarget.withInbox([CronDeliveryTarget(id: "local", name: "local")], available: true)
        XCTAssertEqual(CronDeliveryTarget.choices(targets, keeping: "local", runsAgent: false).map(\.id), ["local"])
        XCTAssertEqual(CronDeliveryTarget.choices(targets, keeping: "local", runsAgent: true).map(\.id), ["local", "inbox"])
        // A job Hermes already holds that way still shows what it has.
        XCTAssertEqual(CronDeliveryTarget.choices(targets, keeping: "inbox", runsAgent: false).map(\.id), ["local", "inbox"])
        XCTAssertEqual(CronDeliveryTarget.deliver("inbox", runsAgent: false), "local")
        XCTAssertEqual(CronDeliveryTarget.deliver("inbox", runsAgent: true), "inbox")
        XCTAssertEqual(CronDeliveryTarget.deliver("telegram", runsAgent: false), "telegram")
        // Among several targets, only the Inbox goes.
        XCTAssertEqual(CronDeliveryTarget.deliver("inbox, telegram", runsAgent: false), "telegram")
        XCTAssertEqual(CronDeliveryTarget.deliver("telegram,Inbox,discord", runsAgent: false), "telegram,discord")
        XCTAssertEqual(CronDeliveryTarget.deliver("inbox,telegram", runsAgent: true), "inbox,telegram")
    }
}
