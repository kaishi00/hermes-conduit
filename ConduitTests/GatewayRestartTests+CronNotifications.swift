import XCTest
@testable import Conduit

/// Per-job cron notifications (CronNotifications.swift), kept by the host's
/// notifier plugin. An extension, so no new class to plan.
@MainActor
extension GatewayRestartTests {
    func testCronNotificationsReadTheMutedJobs() async throws {
        var asked: [(String, String, [String: Any]?)] = []
        let client = CronNotificationsClient { path, method, body in
            asked.append((path, method, body))
            return ["ok": true, "muted": ["a1b2c3d4e5f6"]]
        }
        let muted = try await client.muted(profile: "work")
        XCTAssertEqual(muted, ["a1b2c3d4e5f6"])
        XCTAssertEqual(asked.first?.0, "/api/plugins/conduit_push/cron/notifications?profile=work")
        XCTAssertEqual(asked.first?.1, "GET")
    }

    func testCronNotificationsSendTheJobAndChoice() async throws {
        var sent: [String: Any]?
        let client = CronNotificationsClient { _, method, body in
            XCTAssertEqual(method, "PUT")
            sent = body
            return ["ok": true, "muted": []]
        }
        let muted = try await client.setNotify(true, jobID: "job-1", profile: "default")
        XCTAssertEqual(muted, [])
        XCTAssertEqual(sent?["job_id"] as? String, "job-1")
        XCTAssertEqual(sent?["notify"] as? Bool, true)
    }

    func testAMalformedCronNotificationsAnswerThrows() {
        XCTAssertThrowsError(try CronNotificationsClient.parse(["ok": true]))
        XCTAssertThrowsError(try CronNotificationsClient.parse(["ok": false, "muted": []]))
    }

    func testABotChatJobsChoiceIsReadSentAndOptional() async throws {
        var sent: [String: Any]?
        let client = CronNotificationsClient { _, method, body in
            if method == "PUT" { sent = body }
            return ["ok": true, "muted": ["m1"], "act": ["a1"], "shows_reports": true]
        }
        let read = try await client.choices(profile: "default")
        XCTAssertEqual(read, CronNotificationsClient.Choices(muted: ["m1"], act: ["a1"], showsReports: true))
        _ = try await client.setActs(true, jobID: "a1", profile: "default")
        XCTAssertEqual(sent?["job_id"] as? String, "a1")
        XCTAssertEqual(sent?["act"] as? Bool, true)
        XCTAssertNil(sent?["notify"])
        // An older plugin lists no `act`, and Conduit offers no choice there.
        XCTAssertEqual(try CronNotificationsClient.parseChoices(["ok": true, "muted": []]), .init())
        XCTAssertThrowsError(try CronNotificationsClient.parseChoices(["ok": true, "muted": [], "act": "a1"]))
    }

    /// Issue 581: the plugin writes a delivered picture or file as the
    /// `@image:`/`@file:` reference Hermes Desktop shows on the note's user
    /// row; the card draws it as the transcript draws a `MEDIA:` tag, and
    /// the folded card names it instead of showing its path.
    func testABotChatReportDrawsItsPicturesAndFiles() {
        let report = CronBotChatReport(job: "Quiz", report: [
            "@image:/cards/quiz.png",
            "Quiz: kapott?",
            "@file:`/var/mit leer.pdf`",
            "MEDIA:/old/plugin.png",
            "See @image:/x.png here.",
            "@file:/a b.pdf",
            "```",
            "@image:/example.png",
            "```",
        ].joined(separator: "\n"))
        XCTAssertEqual(report.shown, [
            "MEDIA:`/cards/quiz.png`",
            "Quiz: kapott?",
            "MEDIA:`/var/mit leer.pdf`",
            "MEDIA:/old/plugin.png",
            "See @image:/x.png here.",
            "@file:/a b.pdf",
            "```",
            "@image:/example.png",
            "```",
        ].joined(separator: "\n"))
        XCTAssertEqual(report.preview.components(separatedBy: "\n").prefix(4), ["quiz.png", "Quiz: kapott?", "mit leer.pdf", "plugin.png"])
        XCTAssertEqual(CronBotChatReport(job: "News", report: "Rain at 9.").shown, "Rain at 9.")
        // A list marker goes, so the tag is a line of its own and the folded
        // card names it; a quote and a math block stay as written.
        let marked = CronBotChatReport(job: "Q", report: "- @image:/cards/a.png\n  > @file:/cards/b.pdf\n$$\n@image:/x.png\n$$\n@file:\"")
        XCTAssertEqual(marked.shown, "MEDIA:`/cards/a.png`\n  > @file:/cards/b.pdf\n$$\n@image:/x.png\n$$\n@file:\"")
        XCTAssertEqual(marked.preview.components(separatedBy: "\n").first, "a.png")
        let bracketMath = "\\[\n@image:/x.png\n\\]\n@image:/after.png"
        XCTAssertEqual(CronBotChatReport(job: "Q", report: bracketMath).shown, "\\[\n@image:/x.png\n\\]\nMEDIA:`/after.png`")
        // A CRLF report reads as an LF one: the fence closes, the bare
        // reference after it is a picture.
        let crlf = CronBotChatReport.parse("[Cron job \"Q\" report: shown in the chat, no reply asked for]\r\n```\r\n@image:/in/code.png\r\n```\r\n@image:/after.png\r\n")
        XCTAssertEqual(crlf?.job, "Q")
        XCTAssertEqual(crlf?.shown, "```\n@image:/in/code.png\n```\nMEDIA:`/after.png`")
        // Two references on a line, quoted or run together, stay as written.
        for twoFiles in ["@file:\"/tmp/a.pdf\" @file:\"/tmp/b.pdf\"", "@file:/tmp/a.pdf,@file:/tmp/b.pdf"] {
            XCTAssertEqual(CronBotChatReport(job: "Q", report: twoFiles).shown, twoFiles)
        }
        // A backtick line inside a tilde fence doesn't close it.
        XCTAssertEqual(
            CronBotChatReport(job: "Q", report: "~~~\n```\n@image:/in/code.png\n~~~\n@image:/after.png").shown,
            "~~~\n```\n@image:/in/code.png\n~~~\nMEDIA:`/after.png`"
        )
        // The folded card leaves a tag in code or math as written too.
        let examples = CronBotChatReport(job: "Q", report: "```\nMEDIA:/example.png\n```\n$$\nMEDIA:/m.png\n$$\nMEDIA:/real.png")
        XCTAssertEqual(examples.preview, "```\nMEDIA:/example.png\n```\n$$\nMEDIA:/m.png\n$$\nreal.png")
    }

    func testABotChatReportReadsAsTheJobAndItsReport() {
        let report = CronBotChatReport.parse(
            "[Cron job \"Morning news\" report: shown in the chat, no reply asked for]\n\nRain at 9.\n\n- Bring a coat"
        )
        XCTAssertEqual(report, CronBotChatReport(job: "Morning news", report: "Rain at 9.\n\n- Bring a coat"))
        XCTAssertNil(CronBotChatReport.parse("[Cron job \"Morning news\" output — scheduled job, not the user.]\n\nRain"))
        XCTAssertNil(CronBotChatReport.parse("Rain at 9."))
        XCTAssertTrue(CronDeliveryTarget.deliversToBotChat("bot-chat"))
        XCTAssertTrue(CronDeliveryTarget.deliversToBotChat("telegram, Bot-Chat:furina"))
        XCTAssertFalse(CronDeliveryTarget.deliversToBotChat("local"))
        XCTAssertFalse(CronDeliveryTarget.deliversToBotChat("bot-chatter"))
    }

    /// Notifier issue 1225: a job that lets the bot act on it is Hermes'
    /// turn, its report under Hermes' wrapper. It reads as the same report,
    /// acted, so the trigger folds to one line above the bot's reply.
    func testAReportTheBotActsOnReadsAsTheTurnsTrigger() {
        let turn = "[Cronjob \"Proposals\" output — scheduled job, not the user. Review it, act on anything that needs action, and summarize for the chat.]\r\n\r\nid: p-0412\nchoices: 1) draft 2) list"
        XCTAssertEqual(
            CronBotChatReport.parse(turn),
            CronBotChatReport(job: "Proposals", report: "id: p-0412\nchoices: 1) draft 2) list", acted: true)
        )
        XCTAssertEqual(
            CronBotChatReport.parse("[Cronjob \"Feed \"Rex\" at noon\" output — scheduled job, not the user.]\n\nRex ate"),
            CronBotChatReport(job: "Feed \"Rex\" at noon", report: "Rex ate", acted: true)
        )
        XCTAssertEqual(
            CronBotChatReport.parse("[Cronjob \"Daily \"output\" check\" output — scheduled job, not the user.]\n\nAll fine [ok]"),
            CronBotChatReport(job: "Daily \"output\" check", report: "All fine [ok]", acted: true)
        )
        XCTAssertEqual(
            CronBotChatReport.parse("[Cronjob \"Deploys\" output — scheduled job. Check \"git status\" output, summarize [briefly].]\n\nclean"),
            CronBotChatReport(job: "Deploys", report: "clean", acted: true)
        )
        XCTAssertEqual(CronBotChatReport.parse("[Cronjob \"Plain\" output]\nok"), CronBotChatReport(job: "Plain", report: "ok", acted: true))
        XCTAssertNil(CronBotChatReport.parse("[Cronjob \"\" output — scheduled job, not the user.]\n\nx"))
        XCTAssertNil(CronBotChatReport.parse("[Cronjob \"x\" outputs]"))
        // Only the whole first line is the wrapper (issue 3716): one that runs
        // past it, or has text after its `]`, reads as a notice.
        XCTAssertNil(CronBotChatReport.parse("[Cronjob \"Proposals\" output — scheduled job,\nnot the user.]\n\nx"))
        XCTAssertNil(CronBotChatReport.parse("[Cronjob \"Proposals\" output — scheduled job, not the user.] Review it.\n\nx"))
        XCTAssertNil(CronBotChatReport.parse("[Cronjob \"Plain\" output] ok"))
        XCTAssertEqual(CronBotChatReport.parse("[Cron job \"N\" report: shown in the chat, no reply asked for]\n\nRain")?.acted, false)

        let messages = MessageNormalizer.normalizeMessages([
            .object([
                "id": .number(1), "role": .string("user"), "content": .string(turn),
                "display_kind": .string("internal_notification")
            ]),
            .object(["id": .number(2), "role": .string("assistant"), "content": .string("Want me to draft them?")])
        ])
        XCTAssertEqual(messages.map(\.role), [.system, .assistant])
        XCTAssertEqual(CronBotChatReport.parse(messages[0].content)?.acted, true)

        // A compaction handed the row back untyped: it still reads as the note.
        let untyped = MessageNormalizer.normalizeMessages([
            .object(["id": .number(3), "role": .string("user"), "content": .string(turn)])
        ])
        XCTAssertEqual(untyped.map(\.role), [.system])
        XCTAssertEqual(untyped.first?.displayKind, "internal_notification")
        XCTAssertEqual(CronBotChatReport.parse(untyped.first?.content ?? "")?.job, "Proposals")
    }

    func testSetCronJobLetsBotActDropsStaleResponseAfterDashboardSwitch() async throws {
        let suite = "CronNotificationsSwitchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashA = SavedDashboard(id: UUID(), label: "A", normalizedURL: "http://127.0.0.1:1")
        let dashB = SavedDashboard(id: UUID(), label: "B", normalizedURL: "http://127.0.0.1:2")
        let registry = SavedDashboardRegistry(activeDashboardID: dashA.id, dashboards: [dashA, dashB])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion,
            capabilities: [CronNotificationsClient.capability, CronNotificationsClient.botChatReportsCapability]
        ))

        let held = HeldDashboardRequests(baseURL: dashA.normalizedURL, dashboardID: dashA.id)
        addTeardownBlock { @MainActor in held.shutdown() }
        appState.dashboardTicketBridge = held.bridge

        let save = Task {
            try await appState.setCronJobLetsBotAct(true, jobID: "job-1", profile: "default")
        }
        try await held.waitForRequests(1)

        // Dashboard switched mid-flight.
        appState.savedDashboardRegistry.activeDashboardID = dashB.id
        try await held.answer(["ok": true, "muted": ["m1"], "act": ["job-1"], "shows_reports": true])
        try await save.value

        XCTAssertFalse(appState.shownBot.cronActingJobIDs.contains("job-1"), "stale response must not mutate switched dashboard's bot state")
        XCTAssertFalse(appState.shownBot.cronMutedJobIDs.contains("m1"))
        XCTAssertFalse(appState.shownBot.cronShowsBotChatReports)
    }

    func testOverlappingAndCrossDashboardSetCronJobLetsBotActPreservesAuthoritativeSave() async throws {
        let suite = "CronNotificationsOverlapTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashA = SavedDashboard(id: UUID(), label: "A", normalizedURL: "http://127.0.0.1:1")
        let dashB = SavedDashboard(id: UUID(), label: "B", normalizedURL: "http://127.0.0.1:2")
        let registry = SavedDashboardRegistry(activeDashboardID: dashA.id, dashboards: [dashA, dashB])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
        appState.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion,
            capabilities: [CronNotificationsClient.capability, CronNotificationsClient.botChatReportsCapability]
        ))

        let heldA = HeldDashboardRequests(baseURL: dashA.normalizedURL, dashboardID: dashA.id)
        let heldB = HeldDashboardRequests(baseURL: dashB.normalizedURL, dashboardID: dashB.id)
        addTeardownBlock { @MainActor in heldA.shutdown(); heldB.shutdown() }
        appState.dashboardTicketBridge = heldA.bridge

        // 1. Overlapping saves on the same dashboard: earlier call finishing first must NOT bump
        // generation and discard the newer authoritative call's response.
        let save1 = Task { try await appState.setCronJobLetsBotAct(true, jobID: "job-1", profile: "default") }
        try await heldA.waitForRequests(1)
        let save2 = Task { try await appState.setCronJobLetsBotAct(false, jobID: "job-1", profile: "default") }
        try await heldA.waitForRequests(2)

        try await heldA.answer(["ok": true, "muted": [], "act": ["job-1"], "shows_reports": true], at: 0)
        try await save1.value
        XCTAssertFalse(appState.shownBot.cronActingJobIDs.contains("job-1"), "superseded save1 must be ignored")

        try await heldA.answer(["ok": true, "muted": ["m2"], "act": ["job-2"], "shows_reports": true], at: 0)
        try await save2.value
        XCTAssertEqual(appState.shownBot.cronActingJobIDs, ["job-2"], "authoritative save2 must apply cleanly")
        XCTAssertEqual(appState.shownBot.cronMutedJobIDs, ["m2"])

        // 2. Cross-dashboard switch: Dash A finishing while Dash B's save is in flight must NOT
        // bump Dash B's generation or drop Dash B's response.
        let saveA = Task { try await appState.setCronJobLetsBotAct(true, jobID: "job-a", profile: "default") }
        try await heldA.waitForRequests(3)
        appState.savedDashboardRegistry.activeDashboardID = dashB.id
        appState.dashboardTicketBridge = heldB.bridge

        let saveB = Task { try await appState.setCronJobLetsBotAct(true, jobID: "job-b", profile: "default") }
        try await heldB.waitForRequests(1)

        try await heldA.answer(["ok": true, "muted": [], "act": ["job-a"], "shows_reports": true])
        try await saveA.value

        try await heldB.answer(["ok": true, "muted": [], "act": ["job-b"], "shows_reports": true])
        try await saveB.value
        XCTAssertEqual(appState.shownBot.cronActingJobIDs, ["job-b"], "Dash A finishing must not corrupt Dash B's generation")
    }

    func testPerformAndDeleteCronJobSuppressStaleAndCancelledErrorMessages() async throws {
        let suite = "CronActionsStaleErrorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let dashA = SavedDashboard(id: UUID(), label: "A", normalizedURL: "http://127.0.0.1:1")
        let dashB = SavedDashboard(id: UUID(), label: "B", normalizedURL: "http://127.0.0.1:2")
        let registry = SavedDashboardRegistry(activeDashboardID: dashA.id, dashboards: [dashA, dashB])
        let appState = AppState(defaults: defaults, loadSavedConnection: false, dashboardRegistry: registry)
        let heldA = HeldDashboardRequests(baseURL: dashA.normalizedURL, dashboardID: dashA.id)
        let heldB = HeldDashboardRequests(baseURL: dashB.normalizedURL, dashboardID: dashB.id)
        addTeardownBlock { @MainActor in heldA.shutdown(); heldB.shutdown() }
        appState.dashboardTicketBridge = heldA.bridge

        let job = CronJob(enabled: true, id: "j1")

        // 1. performCronAction error after bridge switch must not clobber errorMessage.
        let pauseTask = Task { await appState.performCronAction(.pause, for: job) }
        try await heldA.waitForRequests(1)
        appState.dashboardTicketBridge = heldB.bridge
        appState.errorMessage = nil
        try await heldA.answer(["error": "boom"], status: 500)
        let paused = await pauseTask.value
        XCTAssertFalse(paused)
        XCTAssertNil(appState.errorMessage, "stale performCronAction failure must not write errorMessage after switch")

        // 2. deleteCronJob error after profile switch must not clobber errorMessage.
        appState.dashboardTicketBridge = heldB.bridge
        appState.activeProfile = "default"
        let deleteTask = Task { await appState.deleteCronJob(job) }
        try await heldB.waitForRequests(1)
        appState.activeProfile = "work"
        appState.errorMessage = nil
        try await heldB.answer(["error": "boom"], status: 500)
        let deleted = await deleteTask.value
        XCTAssertFalse(deleted)
        XCTAssertNil(appState.errorMessage, "stale deleteCronJob failure must not write errorMessage after profile switch")
    }

    /// W13: a handoff note another bot's chat passed into this Bot Chat, and
    /// its receipt in the source chat, parse to the card's markdown body and
    /// draw their file references as `MEDIA:` tags (not raw `@file:` lines).
    func testAHandoffNoteParsesItsEntryAndReceiptAndDrawsItsFile() {
        let entry = [
            "[Conduit handoff from Nahida · one-way, no reply asked for]",
            "From Nahida's chat: [Open chat](conduit://session/20261220_studio?profile=nahida)",
            "",
            "The report is ready.",
            "",
            "@file:`/tmp/Special Delivery findings.md`",
            "",
            "One-way handoff for the user: no reply is asked for."
        ].joined(separator: "\n")
        let parsed = ConduitHandoffNote.parse(entry)
        XCTAssertEqual(parsed?.title, "Conduit handoff from Nahida · one-way, no reply asked for")
        XCTAssertEqual(parsed?.isReceipt, false)
        XCTAssertNil(parsed?.ref)
        XCTAssertEqual(parsed?.shown, [
            "From Nahida's chat: [Open chat](conduit://session/20261220_studio?profile=nahida)",
            "",
            "The report is ready.",
            "",
            "MEDIA:`/tmp/Special Delivery findings.md`",
            "",
            "One-way handoff for the user: no reply is asked for."
        ].joined(separator: "\n"))

        for status in ["queued", "delivered", "acknowledged", "failed"] {
            let receipt = "[Conduit handoff receipt H1 · \(status) for Herta]\nHandoff H1 from Nahida reached Herta's Bot Chat: [Open Herta's Bot Chat](conduit://session/20261220_herta?profile=herta)"
            let note = ConduitHandoffNote.parse(receipt)
            XCTAssertEqual(note?.isReceipt, true)
            XCTAssertEqual(note?.ref, "H1")
            XCTAssertEqual(note?.status, status)
            XCTAssertEqual(note?.title, "Conduit handoff receipt H1 · \(status) for Herta")
            XCTAssertEqual(note?.body, "Handoff H1 from Nahida reached Herta's Bot Chat: [Open Herta's Bot Chat](conduit://session/20261220_herta?profile=herta)")
        }
        XCTAssertNil(ConduitHandoffNote.parse("[Cron job \"News\" report: shown in the chat, no reply asked for]\nx"))
        XCTAssertNil(ConduitHandoffNote.parse("[Conduit handoff receipt H1 · unknown for Herta]\nx"))
        XCTAssertNil(ConduitHandoffNote.parse("[Conduit handoff from Nahida · some other note]\nx"))
        XCTAssertNil(ConduitHandoffNote.parse("plain words"))

        // A compaction may hand the row back without its display kind: the
        // completion metadata the plugin always stamps still says it's a note,
        // so it reads as a handoff note and receipt, never as the user's words.
        let untyped = MessageNormalizer.normalizeMessages([
            .object(["id": .number(1), "role": .string("user"), "content": .string(entry),
                     "display_metadata": .object(["completion_note": .array([.string("conduit-handoff:nahida:H1")]),
                                                  "conduit_handoff": .bool(true), "handoff_ref": .string("H1")])]),
            .object(["id": .number(2), "role": .string("user"),
                     "content": .string("[Conduit handoff receipt H1 · delivered for Herta]\nHandoff H1 from Nahida reached Herta's Bot Chat."),
                     "display_metadata": .object(["completion_note": .array([.string("conduit-handoff-receipt:H1:delivered")]),
                                                  "conduit_handoff_receipt": .bool(true), "handoff_ref": .string("H1")])])
        ])
        XCTAssertEqual(untyped.map(\.role), [.system, .system])
        XCTAssertEqual(untyped.map(\.displayKind), ["internal_notification", "internal_notification"])
        XCTAssertEqual(ConduitHandoffNote.parse(untyped[0].content)?.title, "Conduit handoff from Nahida · one-way, no reply asked for")
        XCTAssertEqual(ConduitHandoffNote.parse(untyped[1].content)?.status, "delivered")

        // A person's own message quoting a handoff header stays their message:
        // the header alone never makes a note (hermes-conduit#5076).
        let quoted = MessageNormalizer.normalizeMessages([
            .object(["id": .number(3), "role": .string("user"), "content": .string(entry)]),
            .object(["id": .number(4), "role": .string("user"),
                     "content": .string("[Conduit handoff receipt H1 · delivered for Herta]\nHandoff H1 from Nahida reached Herta's Bot Chat."),
                     "display_metadata": .object(["reactions": .array([])])])
        ])
        XCTAssertEqual(quoted.map(\.role), [.user, .user])
        XCTAssertNil(quoted[0].displayKind)
        XCTAssertNil(quoted[1].displayKind)
        XCTAssertFalse(MessageNormalizer.isUntypedNote(metadata: nil, text: entry))
        XCTAssertTrue(MessageNormalizer.isUntypedNote(
            metadata: AnyCodable.object(["handoff_ref": .string("H1")]), text: entry))
    }
}
