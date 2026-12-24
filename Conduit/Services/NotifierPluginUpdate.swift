//
//  NotifierPluginUpdate.swift
//  Conduit
//
//  Update (or install) the Conduit plugin on the dashboard's host with one
//  tap: Hermes' own plugin route pulls it (POST
//  /api/dashboard/agent-plugins/conduit_push/update, or /install when it
//  isn't there), the gateway restarts so its hooks, tools and skills load
//  (GatewayRestart.swift), and then the dashboard restarts itself through
//  the plugin (POST /api/plugins/conduit_push/self/restart, plugin 0.24+),
//  since Hermes imports a plugin's routes once per dashboard process.
//

import Foundation

/// Where a plugin update stands, for Settings > Conduit plugin and the
/// update notice.
enum NotifierPluginUpdateState: Equatable {
    case idle
    case updating(NotifierPluginUpdateStep)
    /// Done: the dashboard runs `version` now. `stashedEdits`: Hermes' pull
    /// kept the plugin's own conflicting edits in a git stash on the host
    /// (the job's `local_edits_stashed`, notifier issue 1628).
    case updated(version: String?, stashedEdits: Bool = false)
    /// The new plugin is on the host, but this dashboard can't restart
    /// itself (the plugin that was running predates the restart route, or
    /// Hermes refused it). `detail` is Hermes' own words when it gave any.
    /// `gatewayRestarted` false: a host that restarted neither the gateway
    /// nor the dashboard (a plugin host, Hermes Desktop: the job's
    /// `restarts_skipped`, plugin 0.243.6+), so Hermes as a whole needs the
    /// restart, not only the dashboard.
    case needsDashboardRestart(detail: String?, gatewayRestarted: Bool = true)
    case failed(detail: String?)
    /// Hermes' install scan held the update for confirmation (a caution
    /// verdict, plugin 0.192.0+): Update Anyway runs it again accepting it.
    case scanHeld(NotifierPluginScanHold)
    /// Conduit stopped following an update the host still runs; the
    /// host's notification says how it ends.
    case runningOnHost
    /// This Hermes has no plugin routes on its dashboard.
    case unsupported

    var isInProgress: Bool {
        if case .updating = self { return true }
        return false
    }

    /// Held by Hermes' install scan, waiting on Update Anyway.
    var isScanHeld: Bool {
        if case .scanHeld = self { return true }
        return false
    }

    /// Whether Hermes' pull stashed the plugin's own edits: the flag on a
    /// finished update, the note on a failure's or restart's detail. A later
    /// outcome for the same update (a report that shows it running, a gateway
    /// that didn't come back) carries it on (notifier issue 1628).
    var stashedEdits: Bool {
        switch self {
        case .updated(_, let stashed): return stashed
        case .failed(let detail), .needsDashboardRestart(let detail, _):
            return detail?.contains(NotifierPluginUpdater.stashedEditsNote) ?? false
        default: return false
        }
    }

    /// `detail` with the stash note after it when `stashedEdits`.
    static func detail(_ detail: String?, stashedEdits: Bool) -> String? {
        guard stashedEdits, !(detail?.contains(NotifierPluginUpdater.stashedEditsNote) ?? false) else { return detail }
        return [detail, NotifierPluginUpdater.stashedEditsNote].compactMap { $0 }.joined(separator: " ")
    }

    /// A failure, or a held scan: nothing the update pulled can be running.
    var endedWithoutUpdating: Bool {
        switch self {
        case .failed, .scanHeld: return true
        default: return false
        }
    }
}

/// What Hermes' install scan found when it held an update for confirmation:
/// the worst few findings the plugin kept, and how many there were.
struct NotifierPluginScanHold: Equatable {
    struct Finding: Equatable {
        var severity: String
        var category: String?
        var file: String?
        var line: Int?
        var description: String?
    }

    var findings: [Finding]
    var findingCount: Int
    /// Hermes' own words.
    var detail: String?

    /// A failed job's scan refusal, when it can be accepted: only a caution
    /// verdict. A dangerous one Hermes refuses even when accepted.
    init?(job: [String: Any]) {
        guard job["code"] as? String == "scan_blocked", job["scan_verdict"] as? String == "caution" else { return nil }
        findings = (job["scan_findings"] as? [[String: Any]] ?? []).map {
            Finding(severity: $0["severity"] as? String ?? "", category: $0["category"] as? String,
                    file: $0["file"] as? String, line: $0["line"] as? Int, description: $0["description"] as? String)
        }
        findingCount = max(job["scan_finding_count"] as? Int ?? 0, findings.count)
        detail = (job["detail"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// One line per finding: "high · exec · tools/run.py:12: runs a subprocess".
    var findingLines: [String] {
        findings.map { finding in
            Self.oneLine(line(for: finding))
        }
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    private func line(for finding: Finding) -> String {
        let place = finding.file.map { file in finding.line.map { "\(file):\($0)" } ?? file }
        let head = [finding.severity.isEmpty ? nil : finding.severity, finding.category, place]
            .compactMap { $0 }.joined(separator: " · ")
        guard let description = finding.description, !description.isEmpty else { return head }
        return head.isEmpty ? description : "\(head): \(description)"
    }
}

enum NotifierPluginUpdateStep: Equatable {
    /// Hermes is pulling the new plugin.
    case downloading
    /// Hermes is installing the plugin for the first time.
    case installing
    /// The gateway restarts to load the plugin's hooks, tools and skills.
    case restartingGateway(GatewayRestartStage?)
    /// The dashboard waits for chats it is running to finish first.
    case waitingForChats(count: Int)
    /// The dashboard restarts to load the plugin's routes.
    case restartingDashboard
    /// Done on the host: Conduit reconnects and reads the new plugin's
    /// report before it says so, so the notice stays until it's back.
    case reconnecting

    /// Where the step falls in the update, for "Step 2 of 4".
    static let count = 4
    var number: Int {
        switch self {
        case .downloading, .installing: return 1
        case .restartingGateway: return 2
        case .waitingForChats, .restartingDashboard: return 3
        case .reconnecting: return 4
        }
    }
}

/// The update's state and the dashboard it belongs to: an update on one
/// dashboard shows nothing on another. Each run has its own id, so a step
/// from an older run never lands on a newer one.
struct NotifierPluginUpdateSlot: Equatable {
    private(set) var state: NotifierPluginUpdateState = .idle
    private(set) var dashboardID: UUID?
    /// When the running update began, for its elapsed time.
    private(set) var startedAt: Date?
    private var runID: UUID?

    func state(on activeDashboardID: UUID?) -> NotifierPluginUpdateState {
        dashboardID == activeDashboardID ? state : .idle
    }

    /// Whether `id` is the run this slot shows.
    func isRun(_ id: UUID) -> Bool { runID == id }

    /// A restart-only run starts at the gateway restart: nothing downloads.
    mutating func start(on dashboardID: UUID?, first: NotifierPluginUpdateStep = .downloading) -> UUID {
        let id = UUID()
        runID = id
        self.dashboardID = dashboardID
        startedAt = Date()
        state = .updating(first)
        return id
    }

    mutating func update(_ newState: NotifierPluginUpdateState, run id: UUID) {
        // Polls repeat the same step: only a change is published.
        guard runID == id, state != newState else { return }
        state = newState
    }

    /// Keeps the outcome only while its dashboard is still the one in use.
    mutating func finish(_ outcome: NotifierPluginUpdateState, run id: UUID, activeDashboardID: UUID?) {
        guard runID == id else { return }
        if outcome != .idle, dashboardID == activeDashboardID {
            state = outcome
        } else {
            clear()
        }
    }

    /// Replaces how the update ended, when the plugin's report shows it
    /// ended otherwise (AppState.clearSettledNotifierPluginUpdateOutcome).
    mutating func settle(as outcome: NotifierPluginUpdateState) {
        guard state != .idle, !state.isInProgress, !outcome.isInProgress, outcome != .idle else { return }
        state = outcome
    }

    mutating func dismiss() {
        guard !state.isInProgress else { return }
        clear()
    }

    private mutating func clear() {
        state = .idle
        dashboardID = nil
        startedAt = nil
        runID = nil
    }
}

/// Runs one plugin update from the request to the restarted dashboard.
@MainActor
struct NotifierPluginUpdater {
    typealias Request = @MainActor (_ path: String, _ method: String, _ body: [String: Any]?) async throws -> [String: Any]

    static let updatePath = "/api/dashboard/agent-plugins/conduit_push/update"
    static let installPath = "/api/dashboard/agent-plugins/install"
    static let selfRestartPath = "/api/plugins/conduit_push/self/restart"
    static let selfRestartCapability = "self-restart"
    static let selfUpdatePath = "/api/plugins/conduit_push/self/update"
    /// The plugin runs the whole update on the host and notifies when it's
    /// done (plugin 0.63+), so Conduit can be closed while it runs.
    static let selfUpdateCapability = "self-update"
    /// How long Conduit follows an update the host runs before it leaves
    /// the host's notification to say how it ended.
    static let hostFollowLimit: TimeInterval = 900

    /// How long a run may go without a word from its steps before Conduit
    /// stops waiting on it (AppState's watchdog). Every request has its own
    /// timeout, and a followed job is read every few seconds, so the longest
    /// quiet stretch is a Hermes pull's three minutes plus a sign-in: past
    /// that the screen would otherwise sit on its step for good.
    static func stallLimit(for state: NotifierPluginUpdateState) -> TimeInterval? {
        guard case .updating(let step) = state else { return nil }
        switch step {
        case .downloading, .installing: return 360
        // The restarts wait for running chats, on the host or from here, up to their own limits.
        default: return 1_800
        }
    }

    /// How a run that went quiet ended, from the host's job (`job`, nil when
    /// it couldn't be read) and the plugin's report read after it: a job
    /// still running is left to the host's notification, one this run
    /// started says how it ended, a plugin that runs the new version is
    /// updated, and anything else never got going. This run's job is the one
    /// it followed (`followedJobID`), whatever the host's clock says; before
    /// it knew one, a job that began after `runStarted` (desktop#299).
    static func outcomeAfterStall(job: [String: Any]?, plugin: NotifierPluginStatus,
                                  runStarted: Date, followedJobID: String? = nil) -> NotifierPluginUpdateState {
        if let job {
            if hostStep(job) != nil { return .runningOnHost }
            // An earlier update's job (yesterday's "done") says nothing about this one.
            let ours: Bool
            if let followedJobID {
                ours = job["id"] as? String == followedJobID
            } else {
                let started = (job["started_at"] as? Double) ?? (job["started_at"] as? Int).map(Double.init)
                ours = started.map { $0 >= runStarted.timeIntervalSince1970 - 5 } ?? false
            }
            if ours, let outcome = hostOutcome(job) {
                return outcome
            }
        }
        // By version, as a failed run's report is read: a host that manages
        // its plugin never offers an update, but may still run the old one.
        if plugin.settles(.runningOnHost), !plugin.updateAvailable {
            return .updated(version: plugin.runningVersion)
        }
        return .failed(detail: AppLocalization.string("The update didn't get going on the host, so Conduit stopped waiting for it. Try again.", table: .notifications))
    }

    /// How a quiet run ends (outcomeAfterStall), once the gateway serves
    /// too: an update is ready only when `gatewayBack` says the gateway came
    /// back, as after a run that ended on its own. `gatewayBack` is asked
    /// only for an update.
    static func settleStall(job: [String: Any]?, plugin: NotifierPluginStatus, runStarted: Date,
                            followedJobID: String?,
                            gatewayBack: () async -> Bool) async -> NotifierPluginUpdateState {
        let outcome = outcomeAfterStall(job: job, plugin: plugin, runStarted: runStarted, followedJobID: followedJobID)
        guard case .updated = outcome else { return outcome }
        guard await gatewayBack() else {
            // A pull that stashed edits still says so when the gateway is what failed (DeepSeek on #4735).
            return .failed(detail: NotifierPluginUpdateState.detail(AppLocalization.string("The plugin is updated, but the gateway didn't come back. Run hermes gateway status on the host.", table: .notifications), stashedEdits: outcome.stashedEdits))
        }
        return outcome
    }

    /// How long Conduit waits for running chats before the dashboard
    /// restarts. The update is already in place by then.
    static let chatsWaitLimit: TimeInterval = 600
    /// How long the dashboard has to come back after restarting.
    static let comeBackLimit: TimeInterval = 120

    let request: Request
    /// Install rather than update: the plugin isn't on the host.
    var install = false
    /// Signs in to the dashboard again with the saved password. A host
    /// without a fixed dashboard sign-in secret signs everyone out when the
    /// dashboard restarts. Returns whether it worked.
    var renewSignIn: (@MainActor () async -> Bool)?
    /// How many times one run may sign in again.
    static let signInRenewalLimit = 3
    /// Hand the update to the host (`selfUpdateCapability`): Conduit only
    /// follows it. The profile that asked gets the notification.
    var onHost = false
    /// Only the restarts: a host that manages the plugin (`managedBy`) has
    /// put the new plugin on disk itself, and refuses a pull from Conduit.
    var restartOnly = false
    /// The user accepted Hermes' install scan's caution verdict
    /// (`.scanHeld`): the host's job pulls with force.
    var acceptScan = false
    /// The version to go up to, on a host that stays on the stable one
    /// (`NotifierPluginStatus.heldVersion`).
    var heldVersion: String?
    /// The run's first step: a restart-only run downloads nothing.
    private var firstStep: NotifierPluginUpdateStep { restartOnly ? .restartingGateway(nil) : .downloading }
    var profile: String?
    /// The query parameter that names `profile` on the host's update:
    /// `conduit_profile` keeps another profile's update in the dashboard
    /// (`NotifierPluginStatus.updateProfileParameter`).
    var profileParameter = "profile"
    /// Each capabilities answer read after the update: the new plugin's
    /// report, so the screen doesn't wait for another status refresh.
    var report: (@MainActor ([String: Any]) -> Void)?
    /// The id of the host's job this run follows, once it has one: the
    /// watchdog reads how that job ended (outcomeAfterStall).
    var followedJob: (@MainActor (String) -> Void)?
    var pollInterval: Duration = .milliseconds(2_000)
    var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var now: @MainActor () -> Date = { Date() }

    /// Reports each step to `progress` and returns how it ended. Returns
    /// `.idle` when cancelled.
    func run(progress: (NotifierPluginUpdateState) -> Void) async -> NotifierPluginUpdateState {
        await run(request: renewingSignIn(self.request), progress: progress, restartedForHermes: false)
    }

    /// `restartedForHermes`: the dashboard was restarted to load the Hermes
    /// updated under it, so a pull that meets mixed Hermes again isn't retried.
    private func run(request: @escaping Request, progress: (NotifierPluginUpdateState) -> Void,
                     restartedForHermes: Bool) async -> NotifierPluginUpdateState {
        // A restart only when the host still waits on one: the status this
        // was offered from can be stale (another phone finished it).
        if restartOnly, let current = try? await request(NotifierPluginStatus.path, "GET", nil),
           let runtime = NotifierPluginStatus.runtime(from: current), !runtime.restartNeeded {
            report?(current)
            return .updated(version: runtime.loadedVersion)
        }
        // A managed host's own job runs only the restarts there (plugin
        // 0.147.2+), with the gateway's drain and its root-unit fallback;
        // one that refuses (0.146.0-0.147.1) gets the restarts from here.
        if onHost, !install,
           let outcome = await runOnHost(request: request, progress: progress, restartedForHermes: restartedForHermes) {
            return outcome
        }
        // 1. The new plugin onto the host, unless the host put it there.
        if !restartOnly {
            progress(.updating(install ? .installing : .downloading))
            do {
                var installs = install
                var replaces = false
                if !installs {
                    do {
                        // Installing writes the profile config's plugin list,
                        // so it waits its turn with Settings' saves.
                        try Self.check(try await ProfileConfigWriteQueue.runThrowing { try await request(Self.updatePath, "POST", nil) })
                    } catch let error where Self.isNotInstalled(error) {
                        installs = true
                    } catch let error where Self.needsReinstall(error) {
                        installs = true
                        replaces = true
                    }
                }
                if installs {
                    progress(.updating(.installing))
                    var body: [String: Any] = ["identifier": NotifierPluginStatus.repository, "enable": true]
                    // Replacing the copy on disk takes force. The plugin keeps its
                    // state in the Hermes home, not in its own folder.
                    if replaces { body["force"] = true }
                    try Self.check(try await ProfileConfigWriteQueue.runThrowing { try await request(Self.installPath, "POST", body) })
                }
            } catch {
                if Task.isCancelled { return .idle }
                if !restartedForHermes, Self.httpStatus(of: error) == 400, Self.ranMixedHermes(Self.detail(of: error)) {
                    // Hermes' own pull, in a dashboard Hermes was updated under (issue 1889).
                    let detail = Self.detail(of: error)
                    return await restartForUpdatedHermes(request: request, progress: progress, detail: detail) {
                        await run(request: request, progress: progress, restartedForHermes: true)
                    } ?? .failed(detail: Self.explainingMixedHermes(detail))
                }
                return Self.outcome(forRequestError: error)
            }
        }
        if Task.isCancelled { return .idle }

        // 2. The gateway, for the plugin's hooks, tools and skills.
        progress(.updating(.restartingGateway(nil)))
        let restarter = GatewayRestarter(
            request: { path, method in try await request(path, method, nil) },
            pollInterval: pollInterval,
            sleep: sleep,
            now: now
        )
        let gateway = await restarter.run { state in
            if case .restarting(let stage, _) = state { progress(.updating(.restartingGateway(stage))) }
        }
        switch gateway {
        case .idle:
            return .idle
        case .restarted, .unsupported:
            // Unsupported isn't reached today: every Hermes that serves the
            // agent-plugins update route also serves /api/gateway/restart.
            break
        case .failed(let detail):
            return .failed(detail: detail)
        case .failedToStart, .notBackYet, .requesting, .restarting:
            return .failed(detail: AppLocalization.string("The plugin is updated, but the gateway didn't come back. Run hermes gateway status on the host.", table: .notifications))
        }

        // 3. The dashboard, for the plugin's routes.
        // Right after the gateway restart a read can fail once; ask again.
        var fetched: [String: Any]?
        for attempt in 0..<3 {
            do {
                fetched = try await request(NotifierPluginStatus.path, "GET", nil)
                break
            } catch DashboardTicketBridgeError.signInRequired {
                // Signing in again didn't work: asking again won't either.
                return Self.outcome(forRequestError: DashboardTicketBridgeError.signInRequired)
            } catch {}
            if Task.isCancelled { return .idle }
            if attempt < 2 { do { try await sleep(pollInterval) } catch { return .idle } }
        }
        guard let before = fetched else { return .needsDashboardRestart(detail: nil) }
        let runtime = NotifierPluginStatus.runtime(from: before)
        // A plugin that predates the running-version report also predates
        // the restart route: the old code is still serving.
        guard let runtime else { return .needsDashboardRestart(detail: nil) }
        // A first install is mounted as it lands; nothing old is running.
        guard runtime.restartNeeded else {
            report?(before)
            return .updated(version: runtime.loadedVersion)
        }
        let capabilities = before["capabilities"] as? [String] ?? []
        guard capabilities.contains(Self.selfRestartCapability) else { return .needsDashboardRestart(detail: nil) }
        switch await restartDashboard(from: runtime, request: request, progress: progress) {
        case .ended(let outcome):
            return outcome
        case .back(let json, let after):
            report?(json)
            return after.restartNeeded ? .needsDashboardRestart(detail: nil) : .updated(version: after.loadedVersion)
        }
    }

    private enum DashboardRestart {
        /// The new process answered: its report and what it runs.
        case back([String: Any], NotifierPluginStatus.Runtime)
        /// How the update ends instead.
        case ended(NotifierPluginUpdateState)
    }

    /// Restarts the dashboard through the plugin (`selfRestartPath`), waiting
    /// for its running chats first, and waits for the new process.
    private func restartDashboard(from runtime: NotifierPluginStatus.Runtime, request: Request,
                                  progress: (NotifierPluginUpdateState) -> Void) async -> DashboardRestart {
        let waitStarted = now()
        while true {
            do {
                _ = try await request(Self.selfRestartPath, "POST", nil)
                break
            } catch {
                if Task.isCancelled { return .ended(.idle) }
                switch Self.httpStatus(of: error) {
                case 409:
                    guard let running = Self.runningChatsCount(in: Self.detail(of: error)) else {
                        return .ended(.failed(detail: Self.detail(of: error) ?? UserFacingError.message(for: error)))
                    }
                    guard now().timeIntervalSince(waitStarted) < Self.chatsWaitLimit else {
                        return .ended(.needsDashboardRestart(detail: Self.detail(of: error)))
                    }
                    progress(.updating(.waitingForChats(count: running)))
                    do { try await sleep(pollInterval) } catch { return .ended(.idle) }
                case 404, 405, 501:
                    return .ended(.needsDashboardRestart(detail: Self.detail(of: error)))
                default:
                    return .ended(.failed(detail: UserFacingError.message(for: error)))
                }
            }
        }

        progress(.updating(.restartingDashboard))
        let restartStarted = now()
        while now().timeIntervalSince(restartStarted) < Self.comeBackLimit {
            do { try await sleep(pollInterval) } catch { return .ended(.idle) }
            if Task.isCancelled { return .ended(.idle) }
            // Requests fail while the dashboard is down; the next poll asks
            // again. A refused sign-in means it is back.
            let json: [String: Any]
            do {
                json = try await request(NotifierPluginStatus.path, "GET", nil)
            } catch DashboardTicketBridgeError.signInRequired {
                return .ended(Self.outcome(forRequestError: DashboardTicketBridgeError.signInRequired))
            } catch {
                continue
            }
            guard let after = NotifierPluginStatus.runtime(from: json),
                  after.bootID != runtime.bootID else { continue }
            return .back(json, after)
        }
        return .ended(.failed(detail: AppLocalization.string("The dashboard hasn't come back yet. Check that Hermes is running on the host.", table: .notifications)))
    }

    /// Nil when the run may go on from here, after a start on the host that
    /// started nothing. A host that manages the plugin now, unknown to the
    /// status this started from, never gets Hermes' own pull, nor does one
    /// that can't say: the pull would replace a pinned copy. A restart-only
    /// run pulls nothing: its restarts run from here.
    private func managedRefusal(request: Request) async -> NotifierPluginUpdateState? {
        if restartOnly { return nil }
        let current: [String: Any]
        do {
            current = try await request(NotifierPluginStatus.path, "GET", nil)
        } catch {
            if Task.isCancelled { return .idle }
            return .failed(detail: UserFacingError.message(for: error))
        }
        if let managedBy = NotifierPluginStatus.managedBy(from: current) {
            report?(current)
            return .failed(detail: NotifierPluginStatus.managedText(managedBy))
        }
        return nil
    }

    /// Starts the update on the host and follows it. Nil when the host
    /// can't run it (an older Hermes, a dashboard that can't restart
    /// itself) or the plugin isn't one Hermes can pull: the steps above
    /// then run from here.
    private func runOnHost(request: Request, progress: (NotifierPluginUpdateState) -> Void,
                           restartedForHermes: Bool = false) async -> NotifierPluginUpdateState? {
        progress(.updating(firstStep))
        let path = Self.selfUpdateRequestPath(profile: profile, acceptScan: acceptScan, parameter: profileParameter,
                                              version: heldVersion)
        var job: [String: Any]
        do {
            let started = try await request(path, "POST", nil)
            guard let first = started["job"] as? [String: Any] else { return nil }
            job = first
        } catch DashboardTicketBridgeError.signInRequired {
            return Self.outcome(forRequestError: DashboardTicketBridgeError.signInRequired)
        } catch {
            if Task.isCancelled { return .idle }
            // 409: the host manages the plugin (plugin 0.146.0+) and refuses
            // the update. Never fall back to Hermes' own pull, which would
            // replace the copy the host pinned.
            // A restart-only run pulls nothing either way: the restarts run from here.
            if Self.httpStatus(of: error) == 409 {
                guard restartOnly else { return .failed(detail: Self.detail(of: error)) }
                // 0.147.2+ also answers 409 when nothing waits any more (another
                // phone finished it): restart nothing. Older plugins refuse every
                // job, and their copy still waits, so the restarts run from here.
                if let current = try? await request(NotifierPluginStatus.path, "GET", nil),
                   let runtime = NotifierPluginStatus.runtime(from: current), !runtime.restartNeeded {
                    report?(current)
                    return .updated(version: runtime.loadedVersion)
                }
                return nil
            }
            // No answer at all (a timeout, a dropped connection, the bridge's
            // fetch failure, which reads as status 0) may still have started
            // the job: follow one that runs rather than start a second
            // update from here.
            let status = Self.httpStatus(of: error)
            // Only 404/405/501 mean the host doesn't support self-update yet
            // (older plugin) and may fall back to the legacy client-side flow —
            // and even then only on a host that says it doesn't manage the
            // plugin (issue 2061). Refusals like 403 (_owner_only, notifier
            // 0.255.0 #1479), 429, 400, 423 fail immediately without falling
            // through to legacy update/restart.
            if let status, status != 0 {
                switch status {
                case 404, 405, 501:
                    return await managedRefusal(request: request)
                case 400, 403, 423, 429:
                    return .failed(detail: UserFacingError.message(for: error))
                default:
                    return await managedRefusal(request: request) ?? .failed(detail: UserFacingError.message(for: error))
                }
            }
            if let probe = try? await request(path, "GET", nil),
               let running = probe["job"] as? [String: Any],
               // A held scan ends the job at once: the lost start may have been that.
               Self.hostStep(running) != nil || NotifierPluginScanHold(job: running) != nil {
                job = running
            } else {
                // Nothing runs there.
                return await managedRefusal(request: request)
            }
        }
        guard let jobID = job["id"] as? String else { return nil }
        followedJob?(jobID)
        let started = now()
        // Each answer from the host is progress, even on the same step; a read that
        // failed isn't, so reads that keep failing let the run's watchdog end it.
        var answered = true
        while true {
            if let step = Self.hostStep(job) {
                // A restart-only job opens on "downloading" for its no-op pull.
                if answered { progress(.updating(restartOnly && step == .downloading ? firstStep : step)) }
            } else if let outcome = Self.hostOutcome(job) {
                let pullFailed = job["failed_step"] as? String == "downloading"
                if pullFailed, case .failed(let detail) = outcome, Self.ranMixedHermes(detail) {
                    // Hermes was updated under the running dashboard (issue 1889): its
                    // restart loads the new Hermes whole, then the update runs again.
                    guard !restartedForHermes else { return .failed(detail: Self.explainingMixedHermes(detail)) }
                    return await restartForUpdatedHermes(request: request, progress: progress, detail: detail) {
                        await runOnHost(request: request, progress: progress, restartedForHermes: true)
                    }
                }
                return await finishHostUpdate(outcome, pullFailed: pullFailed,
                                              pullOnly: job["pull_only"] as? Bool == true, request: request)
            } else {
                // A step this Conduit doesn't know (a newer plugin's).
                if answered { progress(.updating(firstStep)) }
            }
            guard now().timeIntervalSince(started) < Self.hostFollowLimit else {
                return .runningOnHost
            }
            do { try await sleep(pollInterval) } catch { return .idle }
            if Task.isCancelled { return .idle }
            // Requests fail while the dashboard restarts; the next poll asks
            // again. A sign-in that couldn't be renewed won't come back.
            let json: [String: Any]
            do {
                json = try await request(path, "GET", nil)
            } catch DashboardTicketBridgeError.signInRequired {
                return Self.outcome(forRequestError: DashboardTicketBridgeError.signInRequired)
            } catch {
                answered = false
                continue
            }
            answered = true
            guard let latest = json["job"] as? [String: Any], latest["id"] as? String == jobID else {
                // The restarted dashboard lost the job: its report says where it stands.
                return await finishHostUpdate(nil, pullFailed: false, request: request)
            }
            job = latest
        }
    }

    /// Restarts a dashboard still running the Hermes it started with, then
    /// runs the update again (`again`) on the new one.
    private func restartForUpdatedHermes(request: Request, progress: (NotifierPluginUpdateState) -> Void,
                                         detail: String?,
                                         again: () async -> NotifierPluginUpdateState?) async -> NotifierPluginUpdateState? {
        let failed = NotifierPluginUpdateState.failed(detail: Self.explainingMixedHermes(detail))
        // The dashboard answered a moment ago: a read that fails once is asked again.
        var fetched: [String: Any]?
        for attempt in 0..<3 {
            do {
                fetched = try await request(NotifierPluginStatus.path, "GET", nil)
                break
            } catch DashboardTicketBridgeError.signInRequired {
                // Signing in again didn't work: that, not the restart, is what to fix.
                return Self.outcome(forRequestError: DashboardTicketBridgeError.signInRequired)
            } catch {}
            if Task.isCancelled { return .idle }
            if attempt < 2 { do { try await sleep(pollInterval) } catch { return .idle } }
        }
        guard let json = fetched, let runtime = NotifierPluginStatus.runtime(from: json),
              (json["capabilities"] as? [String] ?? []).contains(Self.selfRestartCapability) else { return failed }
        switch await restartDashboard(from: runtime, request: request, progress: progress) {
        case .ended(.idle):
            return .idle
        case .ended(let outcome) where outcome == Self.outcome(forRequestError: DashboardTicketBridgeError.signInRequired):
            return outcome
        case .ended:
            return failed
        case .back:
            return await again()
        }
    }

    /// Hermes' pull failing inside Hermes' own code with a name it can't
    /// find: the running dashboard mixes the Hermes it started with and the
    /// one updated under it ("'PythonDeclaration' object has no attribute
    /// 'installs_packages'", issue 1889).
    static func ranMixedHermes(_ detail: String?) -> Bool {
        guard let detail else { return false }
        return detail.contains("has no attribute '") || detail.contains("cannot import name '")
    }

    /// What to do about a dashboard running mixed Hermes, then Hermes' words:
    /// the notice shows the first lines only.
    static func explainingMixedHermes(_ detail: String?) -> String? {
        guard ranMixedHermes(detail), let detail else { return detail }
        return AppLocalization.string("Hermes was updated on the host while its dashboard kept running. Restart the Hermes dashboard on the host, then update again.", table: .notifications) + "\n\n" + detail
    }

    /// The host's last word, with the new plugin's report. A pull that
    /// failed because Hermes can't pull this plugin (not cloned by Hermes,
    /// not installed) is nil: the steps from here handle those, except on a
    /// host that pulls only (a plugin host, Hermes Desktop: `pull_only`),
    /// where Hermes' own update can't be followed and the job's words stand
    /// (notifier issues 1379, 1514).
    private func finishHostUpdate(_ outcome: NotifierPluginUpdateState?, pullFailed: Bool, pullOnly: Bool = false,
                                  request: Request) async -> NotifierPluginUpdateState? {
        if pullFailed, !pullOnly, case .failed(let detail)? = outcome, let detail {
            let error = DashboardTicketBridgeError.http(status: 400, detail: detail)
            if Self.isNotInstalled(error) || Self.needsReinstall(error) { return nil }
        }
        let json = try? await request(NotifierPluginStatus.path, "GET", nil)
        if let json { report?(json) }
        if let outcome { return outcome }
        guard let runtime = json.flatMap(NotifierPluginStatus.runtime(from:)) else {
            return .failed(detail: AppLocalization.string("The dashboard hasn't come back yet. Check that Hermes is running on the host.", table: .notifications))
        }
        return runtime.restartNeeded ? .needsDashboardRestart(detail: nil) : .updated(version: runtime.loadedVersion)
    }

    /// A running job's step, nil once it ended.
    static func hostStep(_ job: [String: Any]) -> NotifierPluginUpdateStep? {
        switch job["step"] as? String ?? "" {
        case "downloading": return .downloading
        case "restarting_gateway":
            // The host waits for the gateway's running work before the restart, and a restart
            // that meets some lets it finish first (notifier #546).
            let stage = job["gateway_stage"] as? String
            return .restartingGateway(stage == "waiting" || stage == "draining" ? .draining : nil)
        case "waiting_for_chats": return .waitingForChats(count: max(1, job["running_chats"] as? Int ?? 1))
        case "restarting_dashboard": return .restartingDashboard
        default: return nil
        }
    }

    /// The host's update route, for `profile`, named by `parameter`;
    /// `acceptScan` adds `force`, which only Hermes' pull reads (a dangerous
    /// verdict it refuses even so). `version` is the one to go up to, on a
    /// host that stays on the stable version; without it the update brings
    /// the newest.
    static func selfUpdateRequestPath(profile: String?, acceptScan: Bool, parameter: String = "profile",
                                      version: String? = nil) -> String {
        let path = profile.map { DashboardPath.withProfile(selfUpdatePath, profile: $0, parameter: parameter) } ?? selfUpdatePath
        let extras = [acceptScan ? "force=true" : nil, version.map { "version=\($0)" }].compactMap { $0 }
        guard !extras.isEmpty else { return path }
        return path + (path.contains("?") ? "&" : "?") + extras.joined(separator: "&")
    }

    /// How an ended job went; nil while it runs.
    static func hostOutcome(_ job: [String: Any]) -> NotifierPluginUpdateState? {
        let stashed = job["local_edits_stashed"] as? Bool == true
        var detail = (job["detail"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // The pull went through either way: the edits aren't lost, but no longer in use (notifier issue 1628).
        if stashed { detail = [detail, stashedEditsNote].compactMap { $0 }.joined(separator: " ") }
        switch job["step"] as? String ?? "" {
        case "done": return .updated(version: job["loaded_version"] as? String ?? job["version"] as? String, stashedEdits: stashed)
        case "failed" where job["code"] as? String == "restart_needed":
            return .needsDashboardRestart(detail: detail, gatewayRestarted: job["restarts_skipped"] as? Bool != true)
        case "failed":
            // Only a caution verdict can be accepted; a dangerous one stays a failure.
            if let hold = NotifierPluginScanHold(job: job) { return .scanHeld(hold) }
            return .failed(detail: detail)
        default: return nil
        }
    }

    /// The plugin's own words for a pull that stashed its local edits (its STASHED_EDITS_NOTE).
    nonisolated static var stashedEditsNote: String {
        AppLocalization.string("Your own edits to the plugin conflicted with the update, so Hermes kept them in a git stash on the host.", table: .notifications)
    }

    /// Hermes answers some refusals with 200 and `ok: false` (a catalog
    /// re-pin that needs the user's consent): those are failures here.
    private static func check(_ response: [String: Any]) throws {
        guard response["ok"] as? Bool == false else { return }
        let detail = response["error"] as? String
            ?? AppLocalization.string("Hermes didn't apply the update. Update the plugin from the Hermes dashboard.", table: .notifications)
        throw DashboardTicketBridgeError.http(status: 400, detail: detail)
    }

    /// Hermes' update answers 400 "Plugin 'conduit_push' was not found…"
    /// when the plugin isn't installed yet.
    static func isNotInstalled(_ error: Error) -> Bool {
        guard httpStatus(of: error) == 400, let detail = detail(of: error) else { return false }
        return detail.localizedCaseInsensitiveContains("not found")
    }

    /// Hermes updates only a plugin it cloned and recorded itself; one copied
    /// in or installed by an older Hermes answers 400 "…has no owned Git
    /// checkout; reinstall from its source."
    static func needsReinstall(_ error: Error) -> Bool {
        guard httpStatus(of: error) == 400, let detail = detail(of: error) else { return false }
        return detail.localizedCaseInsensitiveContains("no owned Git checkout")
    }

    /// `request`, tried once more after signing in again when the dashboard
    /// answers that the sign-in has expired.
    private func renewingSignIn(_ request: @escaping Request) -> Request {
        guard let renewSignIn else { return request }
        let renewals = SignInRenewals(left: Self.signInRenewalLimit)
        return { path, method, body in
            do {
                return try await request(path, method, body)
            } catch DashboardTicketBridgeError.signInRequired where renewals.left > 0 {
                renewals.left -= 1
                guard await renewSignIn() else { throw DashboardTicketBridgeError.signInRequired }
                return try await request(path, method, body)
            }
        }
    }

    /// "2 chat turns still running…" → 2; 1 when a chat/turn 409 omits the
    /// leading count; nil when the 409 detail is not about running chat turns
    /// (for example, `"409 Conflict"`, `"Self-restart is turned off by host"`,
    /// or a managed host refusing `/self/restart`).
    static func runningChatsCount(in detail: String?) -> Int? {
        guard let detail else { return nil }
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.range(of: #"\b(chats?|turns?)\b"#, options: [.regularExpression, .caseInsensitive]) != nil else {
            return nil
        }
        if let first = trimmed.split(separator: " ").first, let count = Int(first), count > 0 {
            return count
        }
        return 1
    }

    /// "2 chat turns still running…" → 2; 1 when the count can't be read.
    static func runningChats(in detail: String?) -> Int {
        runningChatsCount(in: detail) ?? 1
    }

    static func outcome(forRequestError error: Error) -> NotifierPluginUpdateState {
        switch httpStatus(of: error) {
        case 404, 405, 501: return .unsupported
        case 400: return .failed(detail: explainingMixedHermes(detail(of: error)))
        default: return .failed(detail: UserFacingError.message(for: error))
        }
    }

    static func httpStatus(of error: Error) -> Int? {
        if case DashboardTicketBridgeError.http(let status, _) = error { return status }
        return nil
    }

    static func detail(of error: Error) -> String? {
        guard case DashboardTicketBridgeError.http(_, let detail) = error else { return nil }
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

@MainActor
private final class SignInRenewals {
    var left: Int
    init(left: Int) { self.left = left }
}
