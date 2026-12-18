//
//  SidebarLayoutTests+CronRunHistory.swift
//  Conduit
//
//  A scheduled job's Run history sheet (#1707): the dashboard's per-job
//  route is the answer, an empty one included, and a list of every job's
//  runs only lends a job the runs it can tell are that job's. Only a run
//  with a session opens a chat (issue 3455).
//

import XCTest
@testable import Conduit

@MainActor
private final class CronRunsRequester: DashboardJSONRequester {
    var responsesByPath: [String: [String: Any]] = [:]
    var failingPrefix: String?
    var cancelling = false
    private(set) var paths: [String] = []
    /// Reads whose path starts with this wait until `release()`.
    var holdPrefix: String?
    private var held: [CheckedContinuation<Void, Never>] = []
    var heldCount: Int { held.count }

    func release() {
        holdPrefix = nil
        held.forEach { $0.resume() }
        held.removeAll()
    }

    func requestJSON(
        path: String,
        method: String,
        body: [String: Any]?,
        timeoutMilliseconds: Int,
        maxResponseBytes: Int
    ) async throws -> [String: Any] {
        paths.append(path)
        if let holdPrefix, path.hasPrefix(holdPrefix) {
            await withCheckedContinuation { held.append($0) }
        }
        if cancelling { throw CancellationError() }
        if let failingPrefix, path.hasPrefix(failingPrefix) {
            throw DashboardTicketBridgeError.http(status: 0, detail: "Load failed")
        }
        return responsesByPath.first { path.hasPrefix($0.key) }?.value ?? [:]
    }
}

@MainActor
extension SidebarLayoutTests {
    private func cronRunHistoryState() -> AppState {
        AppState(
            defaults: makeScratchDefaults("CronRunHistory"),
            loadSavedConnection: false,
            chatResumeLifecycleOperations: .live
        )
    }

    func testANeverRunJobsHistoryStaysEmptyWhenTheRouteAnswersNone() async {
        let state = cronRunHistoryState()
        let requester = CronRunsRequester()
        requester.responsesByPath["/api/cron/jobs/aaaaaaaaaaaa/runs"] = [
            "runs": [["id": "cron_aaaaaaaaaaaa_20261103_090000", "title": "Morning brief"]],
        ]
        requester.responsesByPath["/api/cron/jobs/bbbbbbbbbbbb/runs"] = ["runs": []]

        // The gateway's cron.runs lists every job's runs, job A's included.
        var gatewayReads = 0
        let gateway: @MainActor () async throws -> [CronRun]? = {
            gatewayReads += 1
            return [CronRun(id: "cron_aaaaaaaaaaaa_20261103_090000", lastActive: nil, model: nil, preview: nil, profile: nil, startedAt: nil, title: "Morning brief")]
        }

        // Job B never ran, and is the first sheet opened: nothing to clear.
        await state.loadCronRuns(for: CronJob(enabled: true, id: "bbbbbbbbbbbb"), dashboard: requester, gateway: gateway)
        XCTAssertTrue(state.cronRuns.isEmpty, "an empty per-job answer stands")
        XCTAssertTrue(state.cronRunsLoaded)
        XCTAssertEqual(state.cronRunsJobID, "bbbbbbbbbbbb")
        XCTAssertEqual(gatewayReads, 0, "the dashboard's answer needs no cron.runs")

        await state.loadCronRuns(for: CronJob(enabled: true, id: "aaaaaaaaaaaa"), dashboard: requester, gateway: gateway)
        XCTAssertEqual(state.cronRuns.map(\.id), ["cron_aaaaaaaaaaaa_20261103_090000"])

        await state.loadCronRuns(for: CronJob(enabled: true, id: "bbbbbbbbbbbb"), dashboard: requester, gateway: gateway)
        XCTAssertTrue(state.cronRuns.isEmpty)
        XCTAssertTrue(requester.paths.last?.hasPrefix("/api/cron/jobs/bbbbbbbbbbbb/runs") == true)
    }

    func testAnOlderReadThatLandsLastIsDropped() async {
        let state = cronRunHistoryState()
        let requester = CronRunsRequester()
        requester.responsesByPath["/api/cron/jobs/aaaaaaaaaaaa/runs"] = [
            "runs": [["id": "cron_aaaaaaaaaaaa_20261103_090000"]],
        ]
        requester.responsesByPath["/api/cron/jobs/bbbbbbbbbbbb/runs"] = ["runs": []]
        requester.holdPrefix = "/api/cron/jobs/aaaaaaaaaaaa/runs"

        let slow = Task { await state.loadCronRuns(for: CronJob(enabled: true, id: "aaaaaaaaaaaa"), dashboard: requester, gateway: nil) }
        while requester.heldCount == 0 { await Task.yield() }
        // The sheet moved on to job B before job A's read came back.
        await state.loadCronRuns(for: CronJob(enabled: true, id: "bbbbbbbbbbbb"), dashboard: requester, gateway: nil)
        requester.release()
        await slow.value

        XCTAssertEqual(state.cronRunsJobID, "bbbbbbbbbbbb")
        XCTAssertTrue(state.cronRuns.isEmpty)
    }

    func testAnOlderReadOfTheSameJobThatLandsLastIsDropped() async {
        let state = cronRunHistoryState()
        let requester = CronRunsRequester()
        let older: [String: Any] = ["runs": [["id": "cron_aaaaaaaaaaaa_20261103_090000"]]]
        let newer: [String: Any] = ["runs": [["id": "cron_aaaaaaaaaaaa_20261104_090000"]]]
        let job = CronJob(enabled: true, id: "aaaaaaaaaaaa")
        requester.responsesByPath["/api/cron/jobs/aaaaaaaaaaaa/runs"] = older
        requester.holdPrefix = "/api/cron/jobs/aaaaaaaaaaaa/runs"

        let slow = Task { await state.loadCronRuns(for: job, dashboard: requester, gateway: nil) }
        while requester.heldCount == 0 { await Task.yield() }
        // Run now reads again while the sheet's first read is out.
        requester.holdPrefix = nil
        requester.responsesByPath["/api/cron/jobs/aaaaaaaaaaaa/runs"] = newer
        await state.loadCronRuns(for: job, dashboard: requester, gateway: nil)
        requester.responsesByPath["/api/cron/jobs/aaaaaaaaaaaa/runs"] = older
        requester.release()
        await slow.value

        XCTAssertEqual(state.cronRuns.map(\.id), ["cron_aaaaaaaaaaaa_20261104_090000"])
    }

    /// A dashboard switch retires the Run history with the job list: the
    /// runs shown go, and the outgoing dashboard's read still out neither
    /// lands on the next dashboard nor reports its failure there (issue 4268).
    func testADashboardSwitchRetiresTheRunHistoryAndItsReadStillOut() async {
        let state = cronRunHistoryState()
        let requester = CronRunsRequester()
        let job = CronJob(enabled: true, id: "aaaaaaaaaaaa")
        requester.responsesByPath["/api/cron/jobs/aaaaaaaaaaaa/runs"] = [
            "runs": [["id": "cron_aaaaaaaaaaaa_20261103_090000"]],
        ]

        // A history already shown goes at the switch.
        await state.loadCronRuns(for: job, dashboard: requester, gateway: nil)
        XCTAssertEqual(state.cronRuns.map(\.id), ["cron_aaaaaaaaaaaa_20261103_090000"])
        state.retireCronJobsForDashboardSwitch()
        XCTAssertTrue(state.cronRuns.isEmpty)
        XCTAssertFalse(state.cronRunsLoaded)
        XCTAssertNil(state.cronRunsJobID)

        // A read still out when the switch came answers nothing.
        requester.holdPrefix = "/api/cron/jobs/aaaaaaaaaaaa/runs"
        let slow = Task { await state.loadCronRuns(for: job, dashboard: requester, gateway: nil) }
        while requester.heldCount == 0 { await Task.yield() }
        state.retireCronJobsForDashboardSwitch()
        requester.release()
        await slow.value
        XCTAssertTrue(state.cronRuns.isEmpty, "the outgoing dashboard's runs don't land")
        XCTAssertFalse(state.cronRunsLoaded)
        XCTAssertNil(state.cronRunsJobID)

        // Nor does one that fails say so on the next dashboard.
        requester.holdPrefix = "/api/cron/jobs/aaaaaaaaaaaa/runs"
        requester.failingPrefix = "/api/cron/jobs/aaaaaaaaaaaa/runs"
        let failing = Task { await state.loadCronRuns(for: job, dashboard: requester, gateway: nil) }
        while requester.heldCount == 0 { await Task.yield() }
        state.retireCronJobsForDashboardSwitch()
        requester.release()
        await failing.value
        XCTAssertNil(state.cronRunsFailure)
        XCTAssertNil(state.errorMessage)
    }

    func testAFailedReadIsNotANeverRunJob() async {
        let state = cronRunHistoryState()
        let requester = CronRunsRequester()
        requester.failingPrefix = "/api/cron/jobs/aaaaaaaaaaaa/runs"

        await state.loadCronRuns(for: CronJob(enabled: true, id: "aaaaaaaaaaaa"), dashboard: requester, gateway: nil)
        XCTAssertFalse(state.cronRunsLoaded, "no answer, so the sheet can't say the job hasn't run")
        XCTAssertNotNil(state.cronRunsFailure)

        // Offline: nothing to ask is no answer either.
        await state.loadCronRuns(for: CronJob(enabled: true, id: "bbbbbbbbbbbb"), dashboard: nil, gateway: nil)
        XCTAssertFalse(state.cronRunsLoaded)
        XCTAssertNotNil(state.cronRunsFailure)

        // A sheet closed mid-read is no failure.
        requester.cancelling = true
        await state.loadCronRuns(for: CronJob(enabled: true, id: "cccccccccccc"), dashboard: requester, gateway: nil)
        XCTAssertNil(state.cronRunsFailure)
        XCTAssertFalse(state.cronRunsLoaded)
        requester.cancelling = false

        // A later answer clears the failure.
        requester.responsesByPath["/api/cron/jobs/bbbbbbbbbbbb/runs"] = ["runs": []]
        await state.loadCronRuns(for: CronJob(enabled: true, id: "bbbbbbbbbbbb"), dashboard: requester, gateway: nil)
        XCTAssertTrue(state.cronRunsLoaded)
        XCTAssertNil(state.cronRunsFailure)
    }

    func testWithoutTheDashboardOnlyTheJobsOwnRunsAreKept() async {
        let state = cronRunHistoryState()
        func run(_ id: String, job: String? = nil) -> CronRun {
            CronRun(id: id, lastActive: nil, model: nil, preview: nil, profile: nil, startedAt: nil, title: nil, jobID: job)
        }
        let everyJobsRuns = [
            run("cron_aaaaaaaaaaaa_20261103_090000"),
            run("cron_bbbbbbbbbbbb_20261103_100000"),
            run("local-7f3a", job: "aaaaaaaaaaaa"),
            run("local-9c1d"),
        ]
        await state.loadCronRuns(for: CronJob(enabled: true, id: "aaaaaaaaaaaa"), dashboard: nil, gateway: { everyJobsRuns })
        XCTAssertEqual(state.cronRuns.map(\.id), ["cron_aaaaaaaaaaaa_20261103_090000", "local-7f3a"])

        await state.loadCronRuns(for: CronJob(enabled: true, id: "cccccccccccc"), dashboard: nil, gateway: { everyJobsRuns })
        XCTAssertTrue(state.cronRuns.isEmpty)
        XCTAssertTrue(state.cronRunsLoaded)
    }

    func testRunsOfAnotherProfileAreLeftOut() async {
        let state = cronRunHistoryState()
        let profile = state.activeProfile
        let runs = [
            CronRun(id: "cron_aaaaaaaaaaaa_20261103_090000", lastActive: nil, model: nil, preview: nil, profile: profile, startedAt: nil, title: nil),
            CronRun(id: "cron_aaaaaaaaaaaa_20261103_100000", lastActive: nil, model: nil, preview: nil, profile: "someone-else", startedAt: nil, title: nil),
            CronRun(id: "cron_aaaaaaaaaaaa_20261103_110000", lastActive: nil, model: nil, preview: nil, profile: nil, startedAt: nil, title: nil),
        ]
        await state.loadCronRuns(for: CronJob(enabled: true, id: "aaaaaaaaaaaa"), dashboard: nil, gateway: { runs })
        XCTAssertEqual(state.cronRuns.map(\.id), ["cron_aaaaaaaaaaaa_20261103_090000", "cron_aaaaaaaaaaaa_20261103_110000"])
    }

    func testARunBelongsToTheJobItNamesOrItsSessionIDNames() {
        func run(_ id: String, job: String? = nil) -> CronRun {
            CronRun(id: id, lastActive: nil, model: nil, preview: nil, profile: nil, startedAt: nil, title: nil, jobID: job)
        }
        XCTAssertTrue(run("cron_abc123_20261103_090000").isRun(ofJob: "abc123"))
        XCTAssertFalse(run("cron_abc123_20261103_090000").isRun(ofJob: "def456"))
        // A job whose id is another's plus a suffix doesn't take its runs.
        XCTAssertFalse(run("cron_abc_123_20261103_090000").isRun(ofJob: "abc"))
        XCTAssertFalse(run("cron_abc123_2026110_090000").isRun(ofJob: "abc123"))
        // The job the gateway names wins over the id.
        XCTAssertTrue(run("local-7f3a", job: "abc123").isRun(ofJob: "abc123"))
        XCTAssertFalse(run("cron_abc123_20261103_090000", job: "def456").isRun(ofJob: "abc123"))
        // A run that names no job is no job's.
        XCTAssertFalse(run("local-7f3a").isRun(ofJob: "abc123"))
        XCTAssertFalse(run("cron__20261103_090000").isRun(ofJob: ""))
    }

    func testARunDecodesTheJobItNames() throws {
        let data = Data(#"{"id":"local-7f3a","job_id":"abc123","title":"Brief"}"#.utf8)
        let run = try JSONDecoder().decode(CronRun.self, from: data)
        XCTAssertEqual(run.jobID, "abc123")
        XCTAssertTrue(run.isRun(ofJob: "abc123"))

        let named = try JSONDecoder().decode(CronRun.self, from: Data(#"{"id":"local-7f3a","cron_job_id":"def456"}"#.utf8))
        XCTAssertEqual(named.jobID, "def456")

        // An empty or non-string job_id doesn't hide cron_job_id or the row.
        let empty = try JSONDecoder().decode(CronRun.self, from: Data(#"{"id":"local-7f3a","job_id":"","cron_job_id":"def456"}"#.utf8))
        XCTAssertEqual(empty.jobID, "def456")
        let numeric = try JSONDecoder().decode(CronRun.self, from: Data(#"{"id":"local-7f3a","job_id":42}"#.utf8))
        XCTAssertNil(numeric.jobID)
    }

    func testAFloatEpochAndANullTitleKeepTheRunReadable() async throws {
        // What a Hermes host answers for a fire it suppressed before the
        // agent started (#3373).
        let strict = try JSONDecoder().decode(CronRun.self, from: Data(#"{"id":"local-1","title":null,"preview":"","last_active":1795700095.023133,"started_at":1795700095.023133}"#.utf8))
        XCTAssertEqual(strict.lastActive, 1_795_700_095)
        XCTAssertEqual(strict.startedAt, 1_795_700_095)
        XCTAssertNil(strict.title)
        XCTAssertEqual(strict.displayName, "local-1", "a blank preview is no name either")

        // The route's answer as the sheet reads it. A numeric id is past
        // the strict decode, so the last row checks the lenient path's
        // null handling: its null title is no "<null>", and the name stands in.
        let state = cronRunHistoryState()
        let requester = CronRunsRequester()
        requester.responsesByPath["/api/cron/jobs/aaaaaaaaaaaa/runs"] = [
            "runs": [
                ["id": "local-1", "title": NSNull(), "last_active": 1795700095.023133, "model": 7],
                ["id": "local-2", "title": "Daily brief", "started_at": 1795700095.5],
                ["id": 42, "title": NSNull(), "name": "Nightly sweep", "last_active": 1795700095.023133],
                // The dashboard's aliases, read whatever its other fields
                // hold (#3374's reviews), and an epoch written as a string.
                ["id": "local-3", "model": 7, "name": "Nightly sweep", "summary": "Run summary", "lastActive": 1795700095],
                ["id": "local-4", "title": "Weekly", "last_active": "1795700095"],
                // A number is no name: the preview stands in.
                ["id": "local-5", "title": 7, "preview": "Daily brief"],
            ],
        ]
        await state.loadCronRuns(for: CronJob(enabled: true, id: "aaaaaaaaaaaa"), dashboard: requester, gateway: nil)
        XCTAssertEqual(state.cronRuns.map(\.displayName), ["local-1", "Daily brief", "Nightly sweep", "Nightly sweep", "Weekly", "Daily brief"])
        XCTAssertFalse(state.cronRuns.contains { $0.displayName.contains("<null>") })
        XCTAssertEqual(state.cronRuns.map(\.lastActive), [1_795_700_095, nil, 1_795_700_095, 1_795_700_095, 1_795_700_095, nil])
        XCTAssertEqual(state.cronRuns.map(\.startedAt), [nil, 1_795_700_095, nil, nil, nil, nil])
        XCTAssertEqual(state.cronRuns[3].preview, "Run summary")
    }

    func testOnlyASessionRunOpensAChat() async throws {
        // A script job's fire has no session, only its output document, and
        // Hermes says so in `source` (issue 3455). Its id would only fail
        // to open with "session not found".
        let state = cronRunHistoryState()
        let requester = CronRunsRequester()
        requester.responsesByPath["/api/cron/jobs/4f00afd560b2/runs"] = [
            "runs": [
                ["id": "local-409c9669", "source": "cron", "title": "IPv6 sweep", "started_at": 1795830764.98],
                ["id": "cron_output:4f00afd560b2:2026-11-28_10-10-45", "source": "cron_output", "title": "COMPLETED · # Cron Job: backfill", "preview": "**Status:** silent (empty output)", "started_at": 1795831845.0],
                // Nested in `session`, the outer row's source counts when the session's is null.
                ["source": "cron_output", "session": ["id": "cron_output:4f00afd560b2:exec:3", "source": NSNull()]],
                // A row that doesn't say is a session, as before.
                ["id": "cron_4f00afd560b2_20261128_095300"],
                // A kind this app doesn't know is no chat.
                ["id": "future-row", "source": "something_new"],
            ],
        ]
        await state.loadCronRuns(for: CronJob(enabled: true, id: "4f00afd560b2"), dashboard: requester, gateway: nil)
        XCTAssertEqual(state.cronRuns.map(\.opensChat), [true, false, false, true, false])
        XCTAssertEqual(state.cronRuns[1].preview, "**Status:** silent (empty output)")

        // The gateway's rows, read without a dashboard, decode the same.
        let strict = try JSONDecoder().decode(CronRun.self, from: Data(#"{"id":"cron_output:4f00afd560b2:exec:1","source":"cron_output"}"#.utf8))
        XCTAssertFalse(strict.opensChat)
        XCTAssertTrue(try JSONDecoder().decode(CronRun.self, from: Data(#"{"id":"local-1","source":"cron"}"#.utf8)).opensChat)
        let roundTrip = try JSONDecoder().decode(CronRun.self, from: JSONEncoder().encode(strict))
        XCTAssertEqual(roundTrip.source, "cron_output")
    }

    func testARunsTimeReadsAsADateNotAnEpoch() {
        let locale = Locale(identifier: "en_US")
        let run = CronRun(id: "local-1", lastActive: 1_795_700_095, model: nil, preview: nil, profile: nil, startedAt: nil, title: nil)
        let label = run.timeLabel(locale: locale)
        XCTAssertFalse(label.isEmpty)
        XCTAssertNil(label.range(of: #"\d{10}"#, options: .regularExpression), label)
        let millis = CronRun(id: "local-1", lastActive: 1_795_700_095_000, model: nil, preview: nil, profile: nil, startedAt: nil, title: nil)
        XCTAssertEqual(millis.timeLabel(locale: locale), label)
        let started = CronRun(id: "local-1", lastActive: nil, model: nil, preview: nil, profile: nil, startedAt: 1_795_700_095, title: nil)
        XCTAssertEqual(started.timeLabel(locale: locale), label, "the start stands in for a missing last activity")
        XCTAssertEqual(CronRun(id: "x", lastActive: nil, model: nil, preview: nil, profile: nil, startedAt: nil, title: nil).timeLabel(), "")
    }

    // MARK: - What each run's notification came to (notifier issue 1490)

    func testEachRunShowsItsPushOutcomeByExecutionElseSession() async {
        let state = cronRunHistoryState()
        state.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [CronPushOutcome.capability]))
        let requester = CronRunsRequester()
        requester.responsesByPath["/api/cron/jobs/aaaaaaaaaaaa/runs"] = ["runs": [
            ["id": "local-1", "cron_execution_id": "7"],
            ["id": "cron_aaaaaaaaaaaa_20261103_090000"],
            ["id": "local-3", "cron_execution_id": "9"],
        ]]
        requester.responsesByPath[CronPushOutcome.path] = ["ok": true, "runs": [
            ["execution_id": "7", "session_id": "local-1", "outcome": "failed", "reason": "relay_refused:429"],
            ["execution_id": NSNull(), "session_id": "cron_aaaaaaaaaaaa_20261103_090000", "outcome": "muted", "reason": "job_muted"],
            ["execution_id": "9", "outcome": "a-kind-this-app-doesnt-know"],
        ]]
        await state.loadCronRuns(for: CronJob(enabled: true, id: "aaaaaaaaaaaa"), dashboard: requester, gateway: nil)
        XCTAssertEqual(state.cronRuns.map(\.pushOutcome), [
            CronPushOutcome(kind: .failed, reason: "relay_refused:429"),
            CronPushOutcome(kind: .muted, reason: "job_muted"),
            nil,
        ])
        XCTAssertTrue(requester.paths.contains { $0.hasPrefix("\(CronPushOutcome.path)?job_id=aaaaaaaaaaaa") })
        XCTAssertEqual(state.cronRuns[0].pushOutcome?.label,
                       "\(AppLocalization.string("Notification failed", table: .chat)) · \(AppLocalization.string("Relay refused", table: .chat))")
    }

    func testANestedNullExecutionIDKeepsTheOuterOneAndTheNewestRowWins() async {
        let state = cronRunHistoryState()
        state.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [CronPushOutcome.capability]))
        let requester = CronRunsRequester()
        requester.responsesByPath["/api/cron/jobs/aaaaaaaaaaaa/runs"] = ["runs": [
            ["cron_execution_id": "7", "session": ["id": "local-1", "cron_execution_id": NSNull()]],
        ]]
        // The route lists newest first: the first row for a run is its outcome.
        requester.responsesByPath[CronPushOutcome.path] = ["ok": true, "runs": [
            ["execution_id": "7", "outcome": "delivered"],
            ["execution_id": "7", "outcome": "failed", "reason": "unreachable"],
        ]]
        await state.loadCronRuns(for: CronJob(enabled: true, id: "aaaaaaaaaaaa"), dashboard: requester, gateway: nil)
        XCTAssertEqual(state.cronRuns.map(\.executionID), ["7"])
        XCTAssertEqual(state.cronRuns.map(\.pushOutcome), [CronPushOutcome(kind: .delivered, reason: nil)])
    }

    func testWithoutThePluginsRecordTheRunsShowAsBefore() async {
        let state = cronRunHistoryState()
        let requester = CronRunsRequester()
        requester.responsesByPath["/api/cron/jobs/aaaaaaaaaaaa/runs"] = ["runs": [["id": "local-1", "cron_execution_id": "7"]]]
        await state.loadCronRuns(for: CronJob(enabled: true, id: "aaaaaaaaaaaa"), dashboard: requester, gateway: nil)
        XCTAssertEqual(state.cronRuns.map(\.id), ["local-1"])
        XCTAssertNil(state.cronRuns[0].pushOutcome)
        XCTAssertFalse(requester.paths.contains { $0.hasPrefix(CronPushOutcome.path) }, "a plugin without the record isn't asked")

        state.notifierPlugin = NotifierPluginStatus(state: .reported(
            version: NotifierPluginStatus.recommendedVersion, capabilities: [CronPushOutcome.capability]))
        requester.failingPrefix = CronPushOutcome.path
        await state.loadCronRuns(for: CronJob(enabled: true, id: "aaaaaaaaaaaa"), dashboard: requester, gateway: nil)
        XCTAssertEqual(state.cronRuns.map(\.id), ["local-1"], "a failed outcome read keeps the runs")
        XCTAssertNil(state.cronRunsFailure)
    }

    func testAnOutcomesReasonReadsInWordsOrNotAtAll() {
        XCTAssertNil(CronPushOutcome(kind: .delivered, reason: nil).reasonLabel)
        XCTAssertEqual(CronPushOutcome(kind: .delivered, reason: nil).label, AppLocalization.string("Notified", table: .chat))
        XCTAssertEqual(CronPushOutcome(kind: .muted, reason: "nothing_to_report").reasonLabel,
                       AppLocalization.string("Nothing to report", table: .chat))
        XCTAssertNil(CronPushOutcome(kind: .uncertain, reason: "host_stopped").reasonLabel)
        XCTAssertEqual(CronPushOutcome(kind: .uncertain, reason: "host_stopped").label,
                       AppLocalization.string("May not have notified", table: .chat))
    }
}
