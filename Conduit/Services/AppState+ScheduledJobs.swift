//
//  AppState+ScheduledJobs.swift
//  Conduit
//
//  Scheduled (cron) jobs: reading them and their runs, their actions,
//  creating, updating and deleting one, and blueprints. Moved out of
//  AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Scheduled jobs

    /// Whether this Hermes keeps change monitors and continuity
    /// (`monitor_script`/`monitor_url`, and "self" in `context_from`): its
    /// `/api/health` version is 0.21.6 or later. Unreadable counts as no.
    func supportsCronAdvancedRun() async -> Bool {
        guard let dashboardTicketBridge,
              let answer = try? await dashboardTicketBridge.requestJSON(path: "/api/health") else { return false }
        return Self.cronVersionAtLeast(answer["version"] as? String, minimum: "0.21.6")
    }

    /// A Hermes version against a minimum, ignoring a `-` or `+` suffix so a
    /// canary build of a release counts as that release.
    nonisolated static func cronVersionAtLeast(_ version: String?, minimum: String) -> Bool {
        func parts(_ text: String) -> [Int]? {
            let core = text.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? ""
            let pieces = core.split(separator: ".", omittingEmptySubsequences: false)
            guard !pieces.isEmpty else { return nil }
            var numbers: [Int] = []
            for piece in pieces {
                guard let number = Int(piece) else { return nil }
                numbers.append(number)
            }
            return numbers
        }
        guard var have = version.flatMap(parts), let need = parts(minimum) else { return false }
        while have.count < need.count { have.append(0) }
        var wanted = need
        while wanted.count < have.count { wanted.append(0) }
        for (mine, theirs) in zip(have, wanted) where mine != theirs {
            return mine > theirs
        }
        return true
    }

    func loadCronJobs() async {
        let profile = activeProfile
        let generation = shownBot.cronJobsGeneration
        // One read at a time for the list as it is, on the connection and
        // profile it is for: one an edit, a dashboard switch, a reconnect or
        // a profile change made stale since doesn't hold the next back.
        let owner = "\(generation)|\(profile)|"
            + (dashboardTicketBridge.map { "\(ObjectIdentifier($0))" } ?? client.map { "c\(ObjectIdentifier($0))" } ?? "")
        // The same list's read joins the one out: it runs on its own, so a
        // Tasks tab whose task restarted mid-read (tab away and back) still
        // sees it land, rather than finding it held and reading nothing.
        if let running = shownBot.cronJobsRead, running.owner == owner {
            await running.task.value
            return
        }
        // The read's own token, as an owner comes back (A, B, then A again)
        // while an older read for it may still be out.
        let token = UUID()
        let task = Task<Void, Never> { [weak self] in
            await self?.readCronJobs(token: token, profile: profile, generation: generation)
        }
        shownBot.cronJobsRead = (owner, token, task)
        cronJobsLoading = true
        await task.value
    }

    private func readCronJobs(token: UUID, profile: String, generation: Int) async {
        let startedBridge = dashboardTicketBridge
        let startedClient = client
        let dashboardID = activeDashboardID
        defer {
            if shownBot.cronJobsRead?.token == token {
                shownBot.cronJobsRead = nil
                cronJobsLoading = false
            }
        }

        do {
            if let dashboardTicketBridge {
                let result = try await dashboardTicketBridge.requestJSON(path: cronDashboardPath("/api/cron/jobs", profile: profile))
                let values = result["_array"] as? [Any] ?? result["jobs"] as? [Any] ?? []
                let jobs = values.compactMap(decodeCronJob)
                guard profile == activeProfile, generation == shownBot.cronJobsGeneration,
                      self.dashboardTicketBridge === dashboardTicketBridge,
                      shownBot.cronJobsRead?.token == token else { return }
                cronJobs = jobs.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            } else if let client {
                let jobs = try await client.listCronJobs()
                guard profile == activeProfile, self.client === client, generation == shownBot.cronJobsGeneration,
                      shownBot.cronJobsRead?.token == token else { return }
                cronJobs = jobs
            }
            noteSurfaceOpened(.scheduledJobs, dashboardID: dashboardID)
        } catch {
            // A read cancelled under it (the list left, a newer read) didn't fail.
            guard !UserFacingError.isCancellation(error) else { return }
            // A read the outgoing connection failed isn't the next one's to report.
            guard profile == activeProfile, generation == shownBot.cronJobsGeneration,
                  dashboardTicketBridge === startedBridge, client === startedClient,
                  shownBot.cronJobsRead?.token == token else { return }
            // Refused to this account (issue 5183): Scheduled says so in its
            // own place. Nothing goes to the error line, which a chat's
            // composer shows.
            if noteSurfaceRefusal(.scheduledJobs, error, dashboardID: dashboardID) { return }
            errorMessage = AppLocalization.string("Could not load scheduled jobs: \(UserFacingError.message(for: error))")
        }
    }

    /// The jobs listed are the outgoing dashboard's: they go, and a read
    /// still out for them commits nothing (issue 2094). So is the Run
    /// history an open job's sheet shows: it goes too, and its read still
    /// out neither lands nor reports its failure on the next dashboard
    /// (issue 4268).
    func retireCronJobsForDashboardSwitch() {
        shownBot.cronJobsGeneration += 1
        cronJobs = []
        shownBot.cronJobsRead = nil
        cronJobsLoading = false
        shownBot.cronRunsLoad += 1
        cronRuns = []
        cronRunsLoaded = false
        cronRunsFailure = nil
        cronRunsJobID = nil
    }

    /// Whether the jobs listed are still the ones a change was sent for:
    /// the same profile, through the same dashboard's bridge. A change that
    /// landed after either moved on is done on Hermes and changes nothing
    /// here: not the list, and not the generation a read for the list now
    /// shown started on (issue 4267).
    private func showsCronJobs(of profile: String, through bridge: DashboardTicketBridge) -> Bool {
        profile == activeProfile && dashboardTicketBridge === bridge
    }

    /// A change landed: a list read already on its way may predate it, so
    /// it commits nothing. What that read would have brought of the other
    /// jobs is read again, after the change, rather than left for the next
    /// refresh.
    private func supersedeCronJobsRead() {
        let wasReading = shownBot.cronJobsRead != nil
        shownBot.cronJobsGeneration += 1
        if wasReading {
            Task { [weak self] in await self?.loadCronJobs() }
        }
    }

    func loadCronRuns(for job: CronJob) async {
        var gateway: (@MainActor () async throws -> [CronRun]?)?
        if let client {
            gateway = { [weak self] in
                let runs = try await client.cronRuns()
                // A reconnect's new client answers for itself.
                return self?.client === client ? runs : nil
            }
        }
        await loadCronRuns(for: job, dashboard: dashboardTicketBridge, gateway: gateway)
    }

    /// A job's Run history. The dashboard's per-job route is the answer, an
    /// empty one too (a job that hasn't run yet). The gateway's `cron.runs`
    /// lists every job's runs, so it is read only without the dashboard, and
    /// only the runs it can tell are this job's are kept (#1707). The list
    /// belongs to one job: opening another clears it until its answer lands
    /// (`cronRunsLoaded`) or the read fails (`cronRunsFailure`), and only the
    /// newest read's answer is kept.
    func loadCronRuns(
        for job: CronJob,
        dashboard: (any DashboardJSONRequester)?,
        gateway: (@MainActor () async throws -> [CronRun]?)?
    ) async {
        let profile = activeProfile
        if cronRunsJobID != job.id {
            cronRuns = []
            cronRunsLoaded = false
            cronRunsFailure = nil
            cronRunsJobID = job.id
        }
        // A retry shows the spinner again, not the last read's failure.
        cronRunsFailure = nil
        shownBot.cronRunsLoad += 1
        let load = shownBot.cronRunsLoad
        let inProfile: (CronRun) -> Bool = { run in
            guard let owner = run.profile, !owner.isEmpty else { return true }
            return Self.profilesMatch(owner, profile)
        }
        do {
            if let dashboard {
                let path = cronDashboardPath("/api/cron/jobs/\(job.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? job.id)/runs?limit=20", profile: profile)
                let result = try await dashboard.requestJSON(
                    path: path,
                    method: "GET",
                    body: nil,
                    timeoutMilliseconds: 12_000,
                    maxResponseBytes: DataURLLimits.maxJSONResponseBytes
                )
                guard profile == activeProfile, shownBot.cronRunsLoad == load else { return }
                let runs = cronRunValues(from: result).compactMap(decodeCronRun).filter(inProfile)
                answerCronRuns(runs)
                // What each run's notification came to, from the notifier
                // plugin, laid over the runs once it answers; without it, or
                // when the read fails, the runs show as before.
                guard notifierPlugin.reports(CronPushOutcome.capability), !runs.isEmpty,
                      let outcomes = try? await dashboard.requestJSON(
                        path: CronPushOutcome.path(jobID: job.id, profile: profile),
                        method: "GET",
                        body: nil,
                        timeoutMilliseconds: 12_000,
                        maxResponseBytes: DataURLLimits.maxJSONResponseBytes
                      ),
                      profile == activeProfile, shownBot.cronRunsLoad == load else { return }
                cronRuns = CronPushOutcome.merged(runs, with: CronPushOutcome.rows(from: outcomes))
            } else if let gateway, let runs = try await gateway() {
                guard profile == activeProfile, shownBot.cronRunsLoad == load else { return }
                answerCronRuns(runs.filter { $0.isRun(ofJob: job.id) && inProfile($0) })
            } else {
                // Nothing to ask (offline, or the client was replaced mid-read).
                guard profile == activeProfile, shownBot.cronRunsLoad == load, !cronRunsLoaded else { return }
                cronRunsFailure = AppLocalization.string("Connect to Hermes to check.")
            }
        } catch {
            // A sheet closed mid-read: no failure, the next open reads again.
            if UserFacingError.isCancellation(error) { return }
            guard profile == activeProfile, shownBot.cronRunsLoad == load else { return }
            let message = AppLocalization.string("Could not load scheduled-job runs: \(UserFacingError.message(for: error))")
            if cronRunsLoaded {
                errorMessage = message
            } else {
                cronRunsFailure = message
            }
        }
    }

    private func answerCronRuns(_ runs: [CronRun]) {
        cronRuns = runs
        cronRunsLoaded = true
        cronRunsFailure = nil
    }

    func performCronAction(_ action: CronJobAction, for job: CronJob) async -> Bool {
        guard cronJobActionID == nil else { return false }
        let profile = activeProfile
        cronJobActionID = job.id
        defer { cronJobActionID = nil }
        guard let dashboardTicketBridge else { return false }

        do {
            let encodedID = job.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? job.id
            let result = try await dashboardTicketBridge.requestJSON(
                path: cronDashboardPath("/api/cron/jobs/\(encodedID)/\(action.rawValue)", profile: profile),
                method: "POST",
                body: ["profile": profile]
            )
            guard showsCronJobs(of: profile, through: dashboardTicketBridge) else { return false }
            // A list read already on its way predates the action: it would
            // put the job back as it was (issue 4267). The read below is a
            // new one, never a join of that one.
            supersedeCronJobsRead()
            if let updated = decodeCronJob(result), let index = cronJobs.firstIndex(where: { $0.id == job.id }) {
                cronJobs[index] = updated
            } else {
                await loadCronJobs()
            }
            return true
        } catch {
            guard !(error is CancellationError), showsCronJobs(of: profile, through: dashboardTicketBridge) else {
                return false
            }
            // One whole sentence per action: a verb dropped into a shared
            // sentence can't be inflected in most languages.
            let reason = UserFacingError.message(for: error)
            switch action {
            case .pause: errorMessage = AppLocalization.string("Could not pause scheduled job: \(reason)")
            case .resume: errorMessage = AppLocalization.string("Could not resume scheduled job: \(reason)")
            case .trigger: errorMessage = AppLocalization.string("Could not run scheduled job: \(reason)")
            }
            return false
        }
    }

    /// Removes the job from Hermes. Chats from its past runs stay; Hermes
    /// keeps those sessions.
    func deleteCronJob(_ job: CronJob) async -> Bool {
        guard cronJobActionID == nil else { return false }
        let profile = activeProfile
        cronJobActionID = job.id
        defer { cronJobActionID = nil }

        let bridge = dashboardTicketBridge
        do {
            guard let bridge else { throw DashboardTicketBridgeError.notReady }
            let encodedID = job.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? job.id
            _ = try await bridge.requestJSON(
                path: cronDashboardPath("/api/cron/jobs/\(encodedID)", profile: profile),
                method: "DELETE"
            )
            // Gone on Hermes either way. Only the list it was deleted from
            // drops it, and only a read for that list is stale: another
            // profile's or dashboard's read, started since, lands (issue 4267).
            if showsCronJobs(of: profile, through: bridge) {
                supersedeCronJobsRead()
                cronJobs.removeAll { $0.id == job.id }
                shownBot.cronMutedJobIDs.remove(job.id)
                shownBot.cronActingJobIDs.remove(job.id)
            }
            return true
        } catch {
            guard !(error is CancellationError) else { return false }
            if let bridge, !showsCronJobs(of: profile, through: bridge) { return false }
            errorMessage = AppLocalization.string("Could not delete scheduled job: \(UserFacingError.message(for: error))")
            return false
        }
    }

    /// Creates a job on Hermes (#819) and adds it to the list. Throws
    /// Hermes' reason (a schedule it can't read, a missing prompt) for the
    /// editor to show.
    func createCronJob(_ body: [String: Any]) async throws -> CronJob? {
        guard let dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
        let profile = activeProfile
        let result = try await dashboardTicketBridge.requestJSON(
            path: cronDashboardPath("/api/cron/jobs", profile: profile),
            method: "POST",
            body: body
        )
        return await addCreatedCronJob(result, profile: profile, bridge: dashboardTicketBridge)
    }

    /// Changes only the fields in `updates`; the rest of the job stays.
    func updateCronJob(_ job: CronJob, updates: [String: Any]) async throws {
        guard !updates.isEmpty else { return }
        guard let dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
        let profile = activeProfile
        let encodedID = job.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? job.id
        let result = try await dashboardTicketBridge.requestJSON(
            path: cronDashboardPath("/api/cron/jobs/\(encodedID)", profile: profile),
            method: "PUT",
            body: ["updates": updates]
        )
        guard showsCronJobs(of: profile, through: dashboardTicketBridge) else { return }
        // A list read already on its way predates the change.
        supersedeCronJobsRead()
        if let updated = decodeCronJob(result), let index = cronJobs.firstIndex(where: { $0.id == job.id }) {
            cronJobs[index] = updated
        } else {
            await loadCronJobs()
        }
    }

    /// Where a job can deliver: `local`, the Inbox on a Hermes that has
    /// one, and each connected platform.
    func loadCronDeliveryTargets() async throws -> [CronDeliveryTarget] {
        guard let dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
        let result = try await dashboardTicketBridge.requestJSON(
            path: cronDashboardPath("/api/cron/delivery-targets", profile: activeProfile)
        )
        // A launch that hasn't asked for the Inbox yet asks now, so the
        // editor doesn't leave it out on a Hermes that has it.
        if inboxAvailability == .unknown { await refreshHermesInbox() }
        return CronDeliveryTarget.withInbox(
            (result["targets"] as? [Any] ?? []).compactMap(CronDeliveryTarget.init),
            available: shownRuntime.hermesInbox.available
        )
    }

    /// Hermes' blueprint catalog: built-ins and the profile's plugins'.
    func loadCronBlueprints() async throws -> [CronBlueprint] {
        guard let dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
        let result = try await dashboardTicketBridge.requestJSON(
            path: cronDashboardPath("/api/cron/blueprints", profile: activeProfile)
        )
        return (result["blueprints"] as? [Any] ?? []).compactMap(CronBlueprint.init)
    }

    /// Fills a blueprint's blanks and creates its job on Hermes.
    func instantiateCronBlueprint(_ blueprint: CronBlueprint, values: [String: String]) async throws -> CronJob? {
        guard let dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
        let profile = activeProfile
        let result = try await dashboardTicketBridge.requestJSON(
            path: cronDashboardPath("/api/cron/blueprints/instantiate", profile: profile),
            method: "POST",
            body: ["blueprint": blueprint.key, "values": CronBlueprint.instantiateValues(values, fields: blueprint.fields)]
        )
        return await addCreatedCronJob(result, profile: profile, bridge: dashboardTicketBridge)
    }

    private func addCreatedCronJob(_ result: [String: Any], profile: String, bridge: DashboardTicketBridge) async -> CronJob? {
        let created = decodeCronJob(result["job"] ?? result)
        guard showsCronJobs(of: profile, through: bridge) else { return created }
        // A list read already on its way predates the new job.
        supersedeCronJobsRead()
        if let created {
            cronJobs.removeAll { $0.id == created.id }
            cronJobs.append(created)
            cronJobs.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        } else {
            await loadCronJobs()
        }
        return created
    }

    private func cronDashboardPath(_ path: String, profile: String) -> String {
        DashboardPath.withExplicitProfile(path, profile: profile)
    }

    private func decodeCronJob(_ value: Any) -> CronJob? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(CronJob.self, from: data)
    }

    /// Read from the row itself, every alias the gateway and the dashboard
    /// use (`name`, `summary`, `lastActive`, a string or float epoch) and
    /// `session`'s nesting, whatever its other fields hold: a strict decode
    /// first would take a row it can read without them (#3374's reviews).
    private func decodeCronRun(_ value: Any) -> CronRun? {
        guard let rawObject = value as? [String: Any] else { return nil }
        let object = rawObject["session"] as? [String: Any] ?? rawObject
        guard
              let id = stringValue(object["id"] ?? object["session_id"] ?? object["run_id"]), !id.isEmpty else { return nil }
        // A name is a non-blank string: a number isn't one, so the next
        // name stands in for it.
        func text(_ value: Any?) -> String? {
            (value as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        return CronRun(
            id: id,
            lastActive: Self.integerValue(object["last_active"] ?? object["lastActive"]),
            model: stringValue(object["model"]),
            preview: text(object["preview"]) ?? text(object["summary"]),
            profile: stringValue(object["profile"]),
            startedAt: Self.integerValue(object["started_at"] ?? object["startedAt"]),
            title: text(object["title"]) ?? text(object["name"]),
            // The first that names a job, as the strict decode reads it: an
            // empty or non-string one doesn't.
            jobID: ["job_id", "cron_job_id"].lazy.compactMap { object[$0] as? String }.first { !$0.isEmpty },
            // An agent run or a script's output-only fire (issue 3455), from
            // the outer row when a nested `session` doesn't say.
            source: stringValue(object["source"]) ?? stringValue(rawObject["source"]),
            // How its push outcome names it (notifier issue 1490).
            executionID: stringValue(object["cron_execution_id"]) ?? stringValue(rawObject["cron_execution_id"])
        )
    }

    private func cronRunValues(from result: [String: Any]) -> [Any] {
        if let values = result["runs"] as? [Any] ?? result["items"] as? [Any] ?? result["_array"] as? [Any] ?? result["data"] as? [Any] {
            return values
        }
        if let nested = result["data"] as? [String: Any] {
            return nested["runs"] as? [Any] ?? nested["items"] as? [Any] ?? []
        }
        if let nested = result["runs"] as? [String: Any] {
            return nested["items"] as? [Any] ?? nested["results"] as? [Any] ?? []
        }
        return []
    }

    /// A loosely typed JSON integer. Floats truncate toward zero (an epoch
    /// with a fraction), and a number no Int can hold is nil, the same as
    /// for strings, rather than NSNumber.intValue's wrapped garbage. A JSON
    /// boolean is no integer: JSONSerialization hands it back as an NSNumber
    /// that `as? Int` would read as 0 or 1.
    nonisolated static func integerValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber, AnyCodable.isBoolean(number) { return nil }
        if let integer = value as? Int { return integer }
        if let number = value as? NSNumber { return Int(exactly: number.doubleValue.rounded(.towardZero)) }
        if let string = value as? String {
            return Int(string) ?? Double(string).flatMap { Int(exactly: $0.rounded(.towardZero)) }
        }
        return nil
    }

    func booleanValue(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String { return ["true", "1", "yes"].contains(string.lowercased()) }
        return false
    }

    private func stringValue(_ value: Any?) -> String? {
        // JSON null comes back as NSNull, which would describe itself as
        // "<null>" (#3373).
        guard let value, !(value is NSNull) else { return nil }
        let string = String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines)
        return string.isEmpty ? nil : string
    }
}
