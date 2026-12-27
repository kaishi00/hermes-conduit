//
//  CapabilitiesStore.swift
//  Conduit
//
//  Settings > Skills & tools beyond the installed skills and toolsets that
//  AppState already loads: the official skills catalog and its installs,
//  tool call counts, a toolset's backends and keys, MCP servers (Connectors)
//  and agent plugins. One store per Capabilities page, scoped to the active
//  profile; a profile or dashboard switch drops everything it had read, and
//  a request that lands after the switch commits nothing. Each tab opens on
//  the lists it showed last time, kept on the phone, while it asks again
//  (#1533).
//

import Foundation
import Observation

enum CapabilitiesStoreError: LocalizedError, Equatable {
    case notConnected
    case timedOut
    case declined(String)
    /// A Hermes without `PUT /api/mcp/servers`, which edits servers.
    case editUnsupported
    /// Conduit moved to another profile or dashboard before a save was sent.
    case profileChanged

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return AppLocalization.string("Connect to a Hermes dashboard to load capabilities.", table: .bots)
        case .timedOut:
            return AppLocalization.string("Hermes is still working on it. Check again in a moment.", table: .bots)
        case .declined(let reason):
            return reason
        case .editUnsupported:
            return AppLocalization.string("This Hermes can't change servers yet. Update Hermes and try again.", table: .bots)
        case .profileChanged:
            return AppLocalization.string("Conduit switched to another profile, so nothing was saved.", table: .bots)
        }
    }
}

/// How a plugin update went.
enum PluginUpdateOutcome: Equatable {
    case updated(restartRequired: Bool)
    case upToDate
    /// The new catalog pin asks for more than the installed one; nothing
    /// changed until the person accepts these lines.
    case needsConsent(lines: [String])
}

/// What a plugin install left to do.
struct PluginInstallOutcome: Equatable {
    var name: String
    var missingEnv: [String]
    var restartRequired: Bool
}

@MainActor
@Observable
final class CapabilitiesStore {
    /// The reads whose answers the tabs keep on the phone (#1533), per
    /// dashboard and profile, the plugin catalog once per dashboard.
    enum KeptRoute {
        static let officialSkills = "/api/skills/hub/official"
        /// The skill hub's sources, featured skills and installed ones.
        static let skillHub = "/api/skills/hub/sources"
        /// The year's calls per tool: the usage answer's `tools` alone.
        static let toolCalls = "conduit:capability-tool-calls"
        /// The servers and the catalog as Conduit read them (their Codable
        /// copies), so a server's command arguments, which can hold a key,
        /// are never kept.
        static let servers = "/api/mcp/servers"
        static let connectorCatalog = "/api/mcp/catalog"
        /// The answer Settings keeps for the Conduit plugin's status too.
        static let plugins = AppState.KeptRoute.pluginsHub
        static let pluginCatalog = "/api/dashboard/plugins/catalog"
        /// The Conduit plugin's copy of it (notifier#1166): built once and
        /// kept on the host, with only the fields the apps read. A Hermes or
        /// plugin without it answers 501 or no route, and Hermes' own is read.
        static let keptPluginCatalog = "/api/plugins/conduit_push/plugin-catalog"
        /// Where the terminal toolset runs, for its page.
        static let terminalBackends = "/api/tools/terminal/backends"

        /// A detail page's answer (a skill's SKILL.md, a catalog skill's
        /// preview, a toolset's backends): one page's of many, kept for
        /// the pages opened last.
        static func page(_ path: String) -> String {
            OfflineChatCacheStore.lastOpenedRoutePrefix + path
        }
    }

    /// A tab's list drawn from what was kept, until Hermes answers. A
    /// catalog counts on its own: its read can fail while the list's
    /// answers, and it then stays the kept one.
    enum KeptList: Hashable {
        case officialSkills, skillHub, toolCalls, connectors, connectorCatalog, plugins, pluginCatalog
    }

    /// The lists showing their kept copy: each asks Hermes again when its
    /// tab shows, and a change made to one reads it again, since the read
    /// on its way was asked before the change and no longer commits.
    private(set) var showsKept: Set<KeptList> = []

    // Skills
    private(set) var officialSkills: [OfficialSkill] = []
    /// A read of the official skills is on its way, so the tab can say so.
    private(set) var officialSkillsLoading = false
    /// The newest read of the official skills: only it clears the flag.
    /// Its own count, since a change bumps `skillsEpoch` without a read.
    @ObservationIgnored private var officialSkillsRead = 0
    /// The last read of the official skills failed: with none shown, the
    /// tab says so with Try Again rather than "No skills yet".
    private(set) var officialSkillsFailed = false
    private(set) var skillInstalls: [String: CapabilityInstallState] = [:]
    /// The skill hub, nil until read (or kept).
    private(set) var skillHub: SkillHubSnapshot?
    /// Hub skills the profile has installed, identifier -> name: from the
    /// hub's read or the latest search, so a search still marks them when
    /// the sources read failed.
    private(set) var hubInstalled: [String: String] = [:]
    private(set) var skillHubError: String?
    /// A Hermes without the hub's routes: Browse Skill Hub isn't offered.
    private(set) var skillHubMissing = false
    /// Hub skills being removed, by name, and why one failed.
    private(set) var skillRemovals: [String: CapabilityInstallState] = [:]
    private(set) var skillsUpdate: CapabilityInstallState? {
        didSet { gatewayRestartEnded() }
    }
    /// Which hub update is the last one started: an earlier one's check says
    /// nothing about how this one went.
    @ObservationIgnored private var hubSkillsRun = 0
    /// Check for Updates' answer, nil until asked.
    private(set) var hubSkillUpdates: HubSkillUpdatesState?
    /// Catalogs the last check couldn't ask, each with Hermes' reason.
    private(set) var hubSkillCheckProblems: [String] = []
    /// Update All Hub Skills ran to its end and the hub was asked again:
    /// what that check still lists, the update left as it was.
    private(set) var hubSkillsUpdateFinished = false
    @ObservationIgnored private var hubCheckAwaitsUpdate = false
    /// The plugin half of Check for Updates, nil until asked.
    private(set) var pluginCheck: PluginUpdateCheckState?
    /// How each plugin's update from that check went, by its folder.
    private(set) var pluginUpdateRuns: [String: PluginUpdateRun] = [:]
    /// Update Selected is working through its plugins.
    private(set) var pluginUpdatesRunning = false {
        didSet { gatewayRestartEnded() }
    }

    // Tools
    /// Tool name -> calls over the last year; nil until read.
    private(set) var toolCalls: [String: Int]?

    // Connectors
    private(set) var servers: [ConnectorServer] = []
    private(set) var connectorCatalog: [ConnectorCatalogEntry] = []
    private(set) var connectorsLoaded = false
    private(set) var connectorsError: String?
    private(set) var probes: [String: ConnectorProbe] = [:]
    private(set) var probing: Set<String> = []
    private(set) var connectorInstalls: [String: CapabilityInstallState] = [:]

    // Plugins
    private(set) var plugins: [AgentPluginRow] = []
    private(set) var pluginCatalog: [PluginCatalogEntry] = []
    /// A read of the plugin catalog is on its way, so the tab can say so.
    private(set) var pluginCatalogLoading = false
    /// The newest read of the catalog: only it clears the flag. Its own
    /// count, since a change bumps `pluginsEpoch` without a read.
    @ObservationIgnored private var pluginCatalogRead = 0
    /// Bumped by a read and by a change to the catalog's installed flags: a
    /// read asked before such a change no longer commits. Turning a plugin on
    /// or off changes only the installed list (`pluginsEpoch`), so the
    /// catalog read on its way still lands.
    @ObservationIgnored private var pluginCatalogEpoch = 0
    /// The last read of the catalog failed: with none shown, the tab says
    /// so with Try Again rather than leaving the catalog out.
    private(set) var pluginCatalogFailed = false
    private(set) var pluginsLoaded = false
    private(set) var pluginsError: String?
    private(set) var pluginBusy: Set<String> = [] {
        didSet { gatewayRestartEnded() }
    }
    /// When a plugin change that Hermes applies only after a gateway restart
    /// last landed.
    private var pluginsChangedAt: ContinuousClock.Instant?
    /// Whether one still waits for that restart, until `gatewayRestartEnded`.
    /// Not read from the restart itself: the card that says how it went would
    /// be gone before anyone saw or heard it.
    var pluginsNeedRestart: Bool {
        get { pluginsChangedAt != nil }
        set { pluginsChangedAt = newValue ? .now : nil }
    }
    /// Hermes' catalog as it answers, its marks for the dashboard's own
    /// (default) profile: `pluginCatalog` is it with the profile's own.
    @ObservationIgnored private var hermesPluginCatalog: [PluginCatalogEntry] = []
    /// The profile's own plugin list (`plugins.manage` `list`): what it has
    /// from the catalog. Nil until it answers.
    private(set) var pluginRecords: PluginProfileRecords?
    @ObservationIgnored private var pluginRecordsEpoch = 0
    /// Hermes' plugin actions for a profile (`HermesClient.managePlugins`).
    @ObservationIgnored private var pluginManager: PluginManager?
    /// The installed list's read once Hermes' dashboard lets go of the one
    /// it kept from before a change.
    @ObservationIgnored private var pluginsSettle: Task<Void, Never>?
    /// A change waits for that read: until it runs, a refresh leaves the
    /// installed list alone, since Hermes would answer with its kept one.
    @ObservationIgnored private var pluginsSettling = false
    /// Catalog entries installed since Hermes' dashboard last listed what
    /// the profile has: whichever read of the profile's own list wins
    /// lists them, so a slow one the settle read overtakes loses none.
    @ObservationIgnored private var pendingInstalls: Set<String> = []
    /// Hermes' dashboard keeps its plugin list this long
    /// (`_PLUGINS_HUB_CACHE_TTL_SECONDS`, 5 s), and only its own routes
    /// clear it, so after a `plugins.manage` change the list is read again
    /// once it has passed: a read sooner brings back what the change undid.
    @ObservationIgnored var hubSettleDelay: Duration = .milliseconds(5_500)

    /// One of Hermes' plugin actions (`plugins.manage`) for a profile.
    typealias PluginManager = @MainActor (_ action: String, _ profile: String, _ params: [String: Any]) async throws -> [String: Any]

    @ObservationIgnored private weak var requester: (any DashboardJSONRequester)?
    /// Where the profile's answers are kept, and the dashboard's own.
    @ObservationIgnored private var answers: KeptAnswers?
    @ObservationIgnored private var dashboardAnswers: KeptAnswers?
    private(set) var profile = "default"
    /// Bumped on every profile or dashboard switch: work started before it
    /// commits nothing. An editor keeps the one it read under.
    @ObservationIgnored private(set) var generation = 0
    /// Whether the dashboard and bot it was pointed at are still the ones
    /// open. Only its page points it at the next ones, so an update that goes
    /// on after the page closed can't tell from `generation` (#5445).
    @ObservationIgnored private var isOpen: @MainActor () -> Bool = { true }
    /// When its dashboard's last finished gateway restart was asked for.
    @ObservationIgnored private var gatewayRestarted: @MainActor () -> ContinuousClock.Instant? = { nil }
    /// Bumped by every load of a list and every change made to it here: a
    /// load commits only if nothing newer touched its list meanwhile, so a
    /// refresh that answers late can't bring back an older list or undo a
    /// switch just flipped.
    @ObservationIgnored private var skillsEpoch = 0
    /// Bumped by every hub read and every install or removal: an answer
    /// asked before a newer one, or before a change, never puts back the
    /// installed skills it saw.
    @ObservationIgnored private var skillHubEpoch = 0
    /// Bumped by each update check and each finished update, so a check
    /// that answers after the update ran doesn't list what it updated.
    @ObservationIgnored private var hubUpdatesCheck = 0
    @ObservationIgnored private var connectorsEpoch = 0
    /// The read whose list is showing.
    @ObservationIgnored private var connectorsShownEpoch = 0
    /// Bumped when a server's entry is saved: a test that started before
    /// tested the old entry.
    @ObservationIgnored private var probeEpochs: [String: Int] = [:]
    @ObservationIgnored private var pluginsEpoch = 0

    /// A connector's probe stays fresh this long, as on Desktop.
    static let probeLifetime: TimeInterval = 300
    static let actionPollInterval: Duration = .milliseconds(1_200)
    static let toolCallsPath = "/api/analytics/usage?days=365"

    /// Points the store at a bridge and profile, and draws what each tab
    /// showed last time there. Every call starts over: the screen calls it
    /// once per dashboard and profile, the first time offline too, as the
    /// kept lists show without a bridge.
    func configure(
        requester: (any DashboardJSONRequester)?,
        profile: String,
        answers: KeptAnswers? = nil,
        dashboardAnswers: KeptAnswers? = nil,
        plugins pluginManager: PluginManager? = nil,
        isOpen: @escaping @MainActor () -> Bool = { true },
        gatewayRestarted: @escaping @MainActor () -> ContinuousClock.Instant? = { nil }
    ) {
        self.isOpen = isOpen
        self.gatewayRestarted = gatewayRestarted
        self.requester = requester
        self.pluginManager = pluginManager
        self.profile = profile
        self.answers = answers
        self.dashboardAnswers = dashboardAnswers
        generation &+= 1
        officialSkills = []
        officialSkillsLoading = false
        officialSkillsFailed = false
        skillInstalls = [:]
        skillHub = nil
        hubInstalled = [:]
        skillHubError = nil
        skillHubMissing = false
        skillRemovals = [:]
        skillsUpdate = nil
        hubSkillUpdates = nil
        hubSkillCheckProblems = []
        hubSkillsUpdateFinished = false
        hubCheckAwaitsUpdate = false
        pluginCheck = nil
        pluginUpdateRuns = [:]
        pluginUpdatesRunning = false
        toolCalls = nil
        servers = []
        connectorCatalog = []
        connectorsLoaded = false
        connectorsError = nil
        probes = [:]
        probing = []
        connectorInstalls = [:]
        plugins = []
        pluginCatalog = []
        hermesPluginCatalog = []
        pluginRecords = nil
        pluginRecordsEpoch &+= 1
        pluginsSettle?.cancel()
        pluginsSettle = nil
        pluginsSettling = false
        pendingInstalls = []
        pluginCatalogLoading = false
        pluginCatalogFailed = false
        pluginsLoaded = false
        pluginsError = nil
        pluginBusy = []
        pluginsNeedRestart = false
        showsKept = []
        showKept()
    }

    private func showKept() {
        if let kept = answers?.kept(KeptRoute.officialSkills) {
            officialSkills = Self.officialSkills(from: kept)
            showsKept.insert(.officialSkills)
        }
        if let kept = answers?.kept(KeptRoute.skillHub) {
            skillHub = SkillHubSnapshot(kept)
            hubInstalled = skillHub?.installed ?? [:]
            showsKept.insert(.skillHub)
        }
        if let kept = answers?.kept(KeptRoute.toolCalls) {
            toolCalls = CapabilityToolsetOrdering.toolCallCounts(from: kept)
            showsKept.insert(.toolCalls)
        }
        if let kept = Self.rows(ConnectorServer.self, under: "servers", in: answers?.kept(KeptRoute.servers)) {
            servers = kept
            showsKept.insert(.connectors)
            if let catalog = Self.rows(ConnectorCatalogEntry.self, under: "entries", in: answers?.kept(KeptRoute.connectorCatalog)) {
                connectorCatalog = catalog
                showsKept.insert(.connectorCatalog)
            }
        }
        if let kept = answers?.kept(KeptRoute.plugins) {
            plugins = AgentPluginRow.list(from: kept)
            showsKept.insert(.plugins)
            if let catalog = dashboardAnswers?.kept(KeptRoute.pluginCatalog) {
                showCatalog(PluginCatalogEntry.list(from: catalog))
                showsKept.insert(.pluginCatalog)
            }
        }
    }

    /// Whether requests go to `owner`'s bridge and profile. False after a
    /// switch until the Capabilities screen points the store at them, so a
    /// detail page never reads the previous dashboard or profile.
    func serves(_ owner: CapabilitySnapshotOwner) -> Bool {
        requester.map { ObjectIdentifier($0) } == owner.bridge && profile == owner.profile
    }

    // MARK: Plugin settings

    /// Saves a plugin's settings form: each new secret to the profile's
    /// `.env` (never read back), then the values through Hermes' plugin
    /// settings call (`write`, given the values and the profile), which
    /// also tells the plugin they changed. Answers the fields as Hermes now
    /// has them. Each profile keeps its own plugin settings, as its own
    /// plugins. A dashboard or profile switch while a write waits stops the
    /// rest, so no key or value lands on the new host or profile; when some
    /// keys were already saved, the error says so.
    /// `generation` is the store's when Save was pressed: a switch before
    /// the save starts writes nothing.
    func savePluginSettings(
        save: PluginSettings.Save,
        generation pressed: Int? = nil,
        write: @escaping @MainActor ([String: Any], String) async throws -> [PluginSettingField]?
    ) async throws -> [PluginSettingField]? {
        let token = pressed ?? generation
        guard token == generation else { throw CapabilitiesStoreError.profileChanged }
        let profile = profile
        let envPath = scoped("/api/env")
        var written: [String] = []
        do {
            for (env, value) in save.secrets.sorted(by: { $0.key < $1.key }) {
                guard token == generation else { throw CapabilitiesStoreError.profileChanged }
                _ = try await request(envPath, method: "PUT", body: DashboardPath.bodyWithProfile(["key": env, "value": value], profile: profile))
                written.append(env)
            }
            guard token == generation else { throw CapabilitiesStoreError.profileChanged }
            let values = PluginSettings.body(save.values)
            return try await ProfileConfigWriteQueue.runThrowing {
                guard token == self.generation else { throw CapabilitiesStoreError.profileChanged }
                return try await write(values, profile)
            }
        } catch where !written.isEmpty && !(error is CancellationError) {
            // Keys already in `.env` stay there: say which, rather than
            // suggest the whole save was undone.
            throw PluginSettings.PartialSave(
                saved: written,
                switched: error as? CapabilitiesStoreError == .profileChanged,
                reason: UserFacingError.message(for: error)
            )
        }
    }

    // MARK: Requests

    private func request(
        _ path: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        timeout: Int = 12_000,
        onlyIn token: Int? = nil
    ) async throws -> [String: Any] {
        guard let requester else { throw CapabilitiesStoreError.notConnected }
        // Still waiting, behind another save or for the dashboard's page,
        // when another bot or dashboard opened: never sent.
        let stillWanted: @MainActor @Sendable () throws -> Void = { [weak self] in
            guard let token else { return }
            guard let self, token == self.generation, self.isOpen() else { throw CancellationError() }
        }
        let send = {
            try await requester.requestJSON(
                path: path,
                method: method,
                body: body,
                timeoutMilliseconds: timeout,
                maxResponseBytes: DataURLLimits.maxJSONResponseBytes,
                beforeSend: stillWanted
            )
        }
        // A backend, connector or install change makes Hermes rewrite the
        // profile config: in turn with every other config save.
        guard Self.writesProfileConfig(method: method, path: path) else { return try await send() }
        return try await ProfileConfigWriteQueue.runThrowing {
            // Asked at its turn too: waiting for the page with a request that
            // won't go out would hold every save behind it.
            try stillWanted()
            return try await send()
        }
    }

    /// Writes Hermes keeps in the profile config. Keys (`/api/env`),
    /// connector tests and reads don't wait for config saves. Sign-ins run
    /// on the gateway (NativeMCPSignIn), not these routes.
    static func writesProfileConfig(method: String, path: String) -> Bool {
        guard method != "GET" else { return false }
        let route = path.split(separator: "?").first.map(String.init) ?? path
        if route.hasSuffix("/test") { return false }
        return !route.hasPrefix("/api/env")
    }

    /// Reads `path` and keeps what `kept` makes of its answer under
    /// `route`, for the tab to open on next time, unless an answer newer
    /// than it is kept by then (#1533).
    private func read(
        _ path: String,
        keptAs route: String,
        in answers: KeptAnswers?,
        timeout: Int = 30_000,
        keeping kept: (([String: Any]) -> [String: Any])? = nil
    ) async throws -> [String: Any] {
        guard let answers else { return try await request(path, timeout: timeout) }
        var answer: [String: Any] = [:]
        _ = try await answers.keep(route, false, {
            answer = try await self.request(path, timeout: timeout)
            return kept?(answer) ?? answer
        })
        return answer
    }

    /// Rows kept as Conduit's own JSON, under `key`. Off the main actor, as
    /// a read's `keeping` runs where the read was asked.
    nonisolated private static func keptJSON<Row: Encodable>(_ rows: [Row], under key: String) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(rows),
              let list = try? JSONSerialization.jsonObject(with: data) else { return [:] }
        return [key: list]
    }

    private static func rows<Row: Decodable>(_ type: Row.Type, under key: String, in answer: [String: Any]?) -> [Row]? {
        guard let list = answer?[key], let data = try? JSONSerialization.data(withJSONObject: list) else { return nil }
        return try? JSONDecoder().decode([Row].self, from: data)
    }

    private func scoped(_ path: String) -> String {
        DashboardPath.withProfile(path, profile: profile)
    }

    private func scopedBody(_ body: [String: Any]) -> [String: Any] {
        DashboardPath.bodyWithProfile(body, profile: profile)
    }

    /// One path segment or query value, percent-encoded.
    static func component(_ value: String) -> String {
        DashboardPath.encodedQueryComponent(value) ?? value
    }

    /// Polls a background action until it stops. A few failed polls in a row
    /// (the dashboard busy installing) are retried; a profile switch ends it.
    private func waitForAction(_ name: String, token: Int, limit: TimeInterval = 900) async throws -> HermesActionStatus {
        let deadline = Date().addingTimeInterval(limit)
        var failures = 0
        while true {
            try await Task.sleep(for: Self.actionPollInterval)
            guard token == generation else { throw CancellationError() }
            do {
                let status = HermesActionStatus(try await request("/api/actions/\(Self.component(name))/status?lines=200"))
                failures = 0
                if !status.running { return status }
            } catch {
                failures += 1
                if failures >= 4 { throw error }
            }
            if Date() > deadline { throw CapabilitiesStoreError.timedOut }
        }
    }

    // MARK: Skills

    func loadOfficialSkills() async {
        let token = generation
        skillsEpoch &+= 1
        let epoch = skillsEpoch
        officialSkillsRead &+= 1
        let skillsRead = officialSkillsRead
        officialSkillsLoading = true
        defer { if token == generation, skillsRead == officialSkillsRead { officialSkillsLoading = false } }
        let answer = try? await read(scoped(KeptRoute.officialSkills), keptAs: KeptRoute.officialSkills, in: answers)
        // Only the newest read that wasn't cut off says whether the catalog
        // failed; one a change overtook can still say it was read.
        if token == generation, skillsRead == officialSkillsRead, !Task.isCancelled {
            if answer != nil { officialSkillsFailed = false } else if epoch == skillsEpoch { officialSkillsFailed = true }
        }
        guard let response = answer, token == generation, epoch == skillsEpoch else { return }
        officialSkills = Self.officialSkills(from: response)
        showsKept.remove(.officialSkills)
    }

    private static func officialSkills(from response: [String: Any]) -> [OfficialSkill] {
        (response["skills"] as? [Any] ?? []).compactMap { OfficialSkill($0) }
    }

    /// A skill's SKILL.md, frontmatter included, kept for its page to open
    /// on next time.
    func skillContent(name: String) async throws -> String {
        let path = Self.skillContentPath(name)
        let response = try await read(scoped(path), keptAs: KeptRoute.page(path), in: answers)
        return response["content"] as? String ?? ""
    }

    /// The SKILL.md the skill's page showed last time, or nil.
    func keptSkillContent(name: String) -> String? {
        answers?.kept(KeptRoute.page(Self.skillContentPath(name)))?["content"] as? String
    }

    private static func skillContentPath(_ name: String) -> String {
        "/api/skills/content?name=\(component(name))"
    }

    /// A catalog skill's SKILL.md before it's installed, kept as a skill's is.
    func skillPreview(identifier: String) async throws -> String {
        let path = Self.skillPreviewPath(identifier)
        let response = try await read(scoped(path), keptAs: KeptRoute.page(path), in: answers, timeout: 45_000)
        return response["skill_md"] as? String ?? ""
    }

    func keptSkillPreview(identifier: String) -> String? {
        answers?.kept(KeptRoute.page(Self.skillPreviewPath(identifier)))?["skill_md"] as? String
    }

    private static func skillPreviewPath(_ identifier: String) -> String {
        "/api/skills/hub/preview?identifier=\(component(identifier))"
    }

    /// Installs a catalog skill (Hermes runs `hermes skills install` in the
    /// background) and waits for it. True once it's installed.
    @discardableResult
    func installSkill(_ skill: OfficialSkill) async -> Bool {
        await installSkill(identifier: skill.identifier, name: skill.name)
    }

    /// Installs a skill from the catalog or the hub by its identifier.
    @discardableResult
    func installSkill(identifier: String, name: String? = nil) async -> Bool {
        let token = generation
        let answers = self.answers
        skillInstalls[identifier] = .running
        do {
            let started = try await request(
                scoped("/api/skills/hub/install"),
                method: "POST",
                body: scopedBody(["identifier": identifier]),
                timeout: 45_000
            )
            guard let action = started["name"] as? String else {
                throw CapabilitiesStoreError.declined(AppLocalization.string("Hermes didn't start the install.", table: .bots))
            }
            let status = try await waitForAction(action, token: token)
            if status.succeeded {
                await keepChange(KeptRoute.officialSkills, list: "skills", field: "installed", to: true, in: answers) {
                    OfficialSkill($0)?.identifier == identifier
                }
            }
            guard token == generation else { return false }
            guard status.succeeded else {
                skillInstalls[identifier] = .failed(status.failureReason ?? AppLocalization.string("The install didn't finish.", table: .bots))
                return false
            }
            skillInstalls[identifier] = nil
            if let index = officialSkills.firstIndex(where: { $0.identifier == identifier }) {
                skillsEpoch &+= 1
                officialSkills[index].installed = true
            }
            skillHubEpoch &+= 1
            // Hermes keys a hub skill by identifier and names it as the
            // catalog does until the next read says otherwise.
            hubInstalled[identifier] = hubInstalled[identifier] ?? name ?? identifier.split(separator: "/").last.map(String.init) ?? identifier
            if showsKept.contains(.officialSkills) { await loadOfficialSkills() }
            if skillHub != nil { await loadSkillHub() }
            return true
        } catch {
            guard token == generation, !(error is CancellationError) else { return false }
            skillInstalls[identifier] = .failed(UserFacingError.message(for: error))
            return false
        }
    }

    // MARK: Skill hub

    /// The hub's sources, featured skills and installed ones, kept for the
    /// Browse Skill Hub page to open on (#1533). A Hermes without the
    /// route has no hub to browse.
    func loadSkillHub() async {
        let token = generation
        skillHubEpoch &+= 1
        let epoch = skillHubEpoch
        do {
            let response = try await read(scoped(KeptRoute.skillHub), keptAs: KeptRoute.skillHub, in: answers, timeout: 45_000)
            guard token == generation, epoch == skillHubEpoch else { return }
            let hub = SkillHubSnapshot(response)
            skillHub = hub
            hubInstalled = hub.installed
            skillHubError = nil
            skillHubMissing = false
            showsKept.remove(.skillHub)
        } catch {
            guard token == generation, epoch == skillHubEpoch, !(error is CancellationError) else { return }
            if Self.isMissingRoute(error) {
                skillHubMissing = true
                return
            }
            // A failed read keeps what's shown.
            skillHubError = UserFacingError.message(for: error)
        }
    }

    /// Searches every source Hermes has (or one). Not kept: a search is
    /// asked again each time.
    func searchSkillHub(_ query: String, source: String? = nil) async throws -> SkillHubResults {
        var path = "/api/skills/hub/search?q=\(Self.component(query))&limit=\(SkillHub.searchLimit)"
        if let source { path += "&source=\(Self.component(source))" }
        let token = generation
        let epoch = skillHubEpoch
        let response = try await request(scoped(path), timeout: 45_000)
        let results = SkillHubResults(response)
        guard token == generation else { throw CancellationError() }
        if epoch == skillHubEpoch { hubInstalled = results.installed }
        return results
    }

    /// Hermes' install-time scan of a hub skill, without installing it.
    /// Never kept: a scan is the skill as it is now.
    func scanHubSkill(identifier: String) async throws -> SkillHubScan {
        SkillHubScan(try await request(scoped("/api/skills/hub/scan?identifier=\(Self.component(identifier))"), timeout: 90_000))
    }

    /// Removes a skill installed from the hub (`hermes skills uninstall`)
    /// and waits for it. True once it's gone.
    @discardableResult
    func removeHubSkill(name: String) async -> Bool {
        let token = generation
        skillRemovals[name] = .running
        do {
            let started = try await request(
                scoped("/api/skills/hub/uninstall"),
                method: "POST",
                body: scopedBody(["name": name]),
                timeout: 45_000
            )
            guard let action = started["name"] as? String else {
                throw CapabilitiesStoreError.declined(AppLocalization.string("Hermes didn't start removing it.", table: .bots))
            }
            let status = try await waitForAction(action, token: token)
            guard token == generation else { return false }
            guard status.succeeded else {
                skillRemovals[name] = .failed(status.failureReason ?? AppLocalization.string("Removing it didn't finish.", table: .bots))
                return false
            }
            skillRemovals[name] = nil
            skillHubEpoch &+= 1
            hubInstalled = hubInstalled.filter { $0.value != name }
            // An official skill removed here can be installed again from
            // the catalog's list.
            let answers = self.answers
            await keepChange(KeptRoute.officialSkills, list: "skills", field: "installed", to: false, in: answers) {
                OfficialSkill($0)?.name == name
            }
            if let index = officialSkills.firstIndex(where: { $0.name == name }) {
                skillsEpoch &+= 1
                officialSkills[index].installed = false
            }
            if skillHub != nil { await loadSkillHub() }
            if !officialSkills.isEmpty { await loadOfficialSkills() }
            return true
        } catch {
            guard token == generation, !(error is CancellationError) else { return false }
            skillRemovals[name] = .failed(UserFacingError.message(for: error))
            return false
        }
    }

    /// Updates every skill installed from the hub (`hermes skills update`)
    /// and waits for it.
    @discardableResult
    func updateHubSkills() async -> Bool {
        let token = generation
        let finished = await runHubSkillsUpdate()
        // Check for Updates was opened on this update: what the hub said
        // before it is out of date now, and Hermes may have left some.
        if token == generation, hubCheckAwaitsUpdate, isOpen() {
            hubCheckAwaitsUpdate = false
            hubSkillUpdates = .checking
            let run = hubSkillsRun
            Task {
                guard token == self.generation else { return }
                guard await self.checkHubSkillUpdates(), token == self.generation, run == self.hubSkillsRun else { return }
                self.hubSkillsUpdateFinished = finished
            }
        }
        return finished
    }

    private func runHubSkillsUpdate() async -> Bool {
        let token = generation
        hubSkillsRun &+= 1
        hubSkillsUpdateFinished = false
        skillsUpdate = .running
        do {
            let started = try await request(scoped("/api/skills/hub/update"), method: "POST", body: scopedBody([:]), timeout: 45_000, onlyIn: token)
            // `skills-update` is the fixed action name Hermes' update route
            // spawns, so an answer without one still points at it.
            let action = started["name"] as? String ?? "skills-update"
            let status = try await waitForAction(action, token: token)
            guard token == generation else { return false }
            guard status.succeeded else {
                skillsUpdate = .failed(status.failureReason ?? AppLocalization.string("The update didn't finish.", table: .bots))
                return false
            }
            skillsUpdate = nil
            // What was listed as having updates has them now, and a check
            // still running asked before the update.
            hubUpdatesCheck &+= 1
            switch hubSkillUpdates {
            case .found, .checking: hubSkillUpdates = .found([])
            // A check that failed before the update says nothing now.
            case .failed: hubSkillUpdates = nil
            case nil: break
            }
            return true
        } catch {
            guard token == generation else { return false }
            skillsUpdate = error is CancellationError ? nil : .failed(UserFacingError.message(for: error))
            return false
        }
    }

    /// Asks Hermes which hub skills have a newer version at their source
    /// (`hermes skills check`, which fetches from every source, so it can
    /// take a minute), as Hermes Desktop's Skills tab does.
    /// False when a newer check, or an update since, answers in its place.
    @discardableResult
    func checkHubSkillUpdates() async -> Bool {
        let token = generation
        hubUpdatesCheck &+= 1
        let check = hubUpdatesCheck
        hubSkillUpdates = .checking
        hubSkillCheckProblems = []
        hubSkillsUpdateFinished = false
        do {
            let answer = try await request(scoped("/api/skills/hub/updates"), timeout: 120_000)
            guard token == generation, check == hubUpdatesCheck else { return false }
            hubSkillCheckProblems = (answer["provider_errors"] as? [Any] ?? []).compactMap { row in
                guard let row = row as? [String: Any] else { return nil }
                return [row["message"], row["code"], row["source"]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty }
            }
            let rows = (answer["updates"] as? [Any] ?? []).compactMap(HubSkillUpdate.init)
            hubSkillUpdates = .found(rows)
        } catch {
            guard token == generation, check == hubUpdatesCheck, !(error is CancellationError) else { return false }
            hubSkillUpdates = Self.isMissingRoute(error)
                ? .failed(AppLocalization.string("Update Hermes to check hub skills for updates.", table: .bots))
                : .failed(UserFacingError.message(for: error))
        }
        return true
    }

    // MARK: Check for Updates (hub skills and plugins)

    /// An update started from Check for Updates is on its way.
    var updatesRunning: Bool {
        skillsUpdate == .running || pluginUpdatesRunning || pluginUpdateRuns.values.contains(.running)
    }

    /// A plugin change waits for the gateway's restart, which is offered once
    /// nothing is on its way: it would cut off the rest of a batch, or an
    /// update, install or removal from a plugin's own page.
    var offersPluginRestart: Bool { pluginsNeedRestart && !updatesRunning && pluginBusy.isEmpty }

    /// Lets go of what the dashboard's last finished restart applied. Asked by
    /// a card once it said how the restart went, and when a change ends, since
    /// the card is hidden meanwhile (#5482). It goes by when the restart was
    /// asked for: a change that landed after that may have missed it.
    func gatewayRestartEnded() {
        guard let changed = pluginsChangedAt, let restarted = gatewayRestarted(), restarted >= changed else { return }
        pluginsChangedAt = nil
    }

    /// `landed` is when Hermes answered, before anything kept is written: a
    /// restart asked for since has loaded the change.
    private func pluginsWaitForRestart(since landed: ContinuousClock.Instant) {
        pluginsChangedAt = max(landed, pluginsChangedAt ?? landed)
        gatewayRestartEnded()
    }

    var checkingForUpdates: Bool { hubSkillUpdates == .checking || pluginCheck == .checking }

    /// A half of the check failed, or the hub couldn't ask one of its catalogs.
    var updateCheckFailed: Bool {
        if case .failed = hubSkillUpdates { return true }
        if case .failed = pluginCheck { return true }
        return !hubSkillCheckProblems.isEmpty
    }

    /// Asks for hub skills and plugins together, only when the person asks.
    /// Each half shows its own answer or failure as it comes. Trying again
    /// (`onlyUnanswered`), or asking while something is still on its way,
    /// asks only a half with no good answer: the other keeps what it says,
    /// how each plugin's update went and any approval it waits for.
    func checkForUpdates(onlyUnanswered: Bool = false) async {
        let keeps = onlyUnanswered || checkingForUpdates || updatesRunning
        let hubUnanswered: Bool
        switch hubSkillUpdates {
        case nil, .failed: hubUnanswered = true
        case .found: hubUnanswered = !hubSkillCheckProblems.isEmpty
        case .checking: hubUnanswered = false
        }
        let pluginsUnanswered: Bool
        switch pluginCheck {
        case nil, .failed: pluginsUnanswered = true
        case .found, .checking: pluginsUnanswered = false
        }
        let asksHub = hubSkillUpdates != .checking && skillsUpdate != .running && (hubUnanswered || !keeps)
        let asksPlugins = pluginCheck != .checking && !pluginUpdatesRunning && (pluginsUnanswered || !keeps)
        if skillsUpdate == .running { hubCheckAwaitsUpdate = true }
        // The last update's failure says nothing about this check.
        if asksHub, case .failed = skillsUpdate { skillsUpdate = nil }
        async let hub = asksHub ? checkHubSkillUpdates() : false
        async let plugins: Void = asksPlugins ? checkPluginUpdates() : ()
        _ = await (hub, plugins)
    }

    /// Which plugins have an update (`plugins.manage` `check`). A read: it
    /// never waits in, or holds up, the queue of config saves, which it
    /// could for as long as a slow source takes.
    func checkPluginUpdates() async {
        let token = generation
        // A list read already on its way still counts if this check fails.
        let epoch = pluginRecordsEpoch
        pluginCheck = .checking
        pluginUpdateRuns = [:]
        do {
            guard let pluginManager else { throw CapabilitiesStoreError.notConnected }
            let answer = try await pluginManager("check", profile, [:])
            guard token == generation else { return }
            if answer["ok"] as? Bool == false { throw Self.refusal(answer) }
            guard let check = PluginUpdateCheck(answer) else { throw HermesError.invalidResponse }
            pluginCheck = .found(check)
            // The same list `list` answers, its update marks now fresh.
            if epoch == pluginRecordsEpoch, let records = PluginProfileRecords(answer) {
                pluginRecordsEpoch &+= 1
                showRecords(records)
            }
        } catch {
            guard token == generation else { return }
            if error is CancellationError {
                pluginCheck = nil
            } else if let code = (error as? RpcError)?.code, PluginUpdateCheck.unsupportedCodes.contains(code) {
                pluginCheck = .failed(AppLocalization.string("Update Hermes to check plugins for updates.", table: .bots))
            } else {
                pluginCheck = .failed(UserFacingError.message(for: error))
            }
        }
    }

    /// Hermes updates its hub skills in one run, all of them. It ends well
    /// even when it leaves one alone (the person's own edits to it), so the
    /// hub is asked again and what still has an update stays listed.
    /// `generation` is the store's when the button was pressed: a switch
    /// before the update starts sends nothing. Answers whether it ended well.
    @discardableResult
    func updateAllHubSkills(generation pressed: Int? = nil) async -> Bool {
        let token = pressed ?? generation
        guard token == generation, skillsUpdate != .running else { return false }
        let finished = await runHubSkillsUpdate()
        guard token == generation else { return false }
        // This check answers a sheet opened again meanwhile, too.
        hubCheckAwaitsUpdate = false
        guard isOpen() else { return false }
        let run = hubSkillsRun
        let answered = await checkHubSkillUpdates()
        guard token == generation else { return false }
        if answered, run == hubSkillsRun { hubSkillsUpdateFinished = finished }
        return finished
    }

    /// The plugins picked, one after another: one that fails or asks for
    /// more never stops the rest.
    func updatePlugins(_ items: [PluginUpdateItem], generation pressed: Int? = nil) async {
        await runPluginUpdates(items, acceptCapabilities: false, pressed: pressed)
    }

    /// Applies an update that asked for more, once its lines were accepted.
    func approvePluginUpdate(_ item: PluginUpdateItem, generation pressed: Int? = nil) async {
        guard case .needsApproval = pluginUpdateRuns[item.id] else { return }
        await runPluginUpdates([item], acceptCapabilities: true, pressed: pressed)
    }

    /// One plugin update at a time, a batch's or an accepted one.
    private func runPluginUpdates(_ items: [PluginUpdateItem], acceptCapabilities: Bool, pressed: Int?) async {
        let token = pressed ?? generation
        guard token == generation, !pluginUpdatesRunning else { return }
        pluginUpdatesRunning = true
        defer { if token == generation { pluginUpdatesRunning = false } }
        for item in items {
            await runPluginUpdate(item, acceptCapabilities: acceptCapabilities)
            guard token == generation else { return }
        }
    }

    private func runPluginUpdate(_ item: PluginUpdateItem, acceptCapabilities: Bool) async {
        let token = generation
        guard pluginUpdateRuns[item.id] != .running else { return }
        pluginUpdateRuns[item.id] = .running
        let run: PluginUpdateRun?
        do {
            switch try await updatePlugin(item.plugin, acceptCapabilities: acceptCapabilities) {
            case .updated: run = .updated
            case .upToDate: run = .upToDate
            case .needsConsent(let lines): run = .needsApproval(lines)
            }
        } catch is CancellationError {
            run = nil
        } catch {
            run = .failed(UserFacingError.message(for: error))
        }
        guard token == generation else { return }
        pluginUpdateRuns[item.id] = run
    }

    /// A route this Hermes doesn't have.
    static func isMissingRoute(_ error: Error) -> Bool {
        if case DashboardTicketBridgeError.http(let status, let detail) = error {
            guard !DashboardTicketBridgeError.isPluginOffDetail(detail) else { return false }
            if status == 405 { return true }
            // Only the framework's bare Not Found means no route: a profile
            // that's gone answers 404 with its own detail.
            let bare = detail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return status == 404 && (bare.isEmpty || bare == "not found")
        }
        return false
    }

    // MARK: Tools

    /// Per-tool calls over a year, which orders the Tools list. A failed
    /// read keeps the counts already read (none at first, so the list falls
    /// back to A-Z and the next visit asks again).
    func loadToolCalls() async {
        let token = generation
        guard let response = try? await read(
            scoped(Self.toolCallsPath),
            keptAs: KeptRoute.toolCalls,
            in: answers,
            keeping: { ["tools": $0["tools"] ?? [Any]()] }
        ), token == generation else { return }
        toolCalls = CapabilityToolsetOrdering.toolCallCounts(from: response)
        showsKept.remove(.toolCalls)
    }

    /// A toolset's backends and their keys, kept for its page to open on
    /// next time.
    func toolsetConfig(name: String) async throws -> ToolsetConfig {
        let path = Self.toolsetConfigPath(name)
        return ToolsetConfig(try await read(scoped(path), keptAs: KeptRoute.page(path), in: answers))
    }

    func keptToolsetConfig(name: String) -> ToolsetConfig? {
        answers?.kept(KeptRoute.page(Self.toolsetConfigPath(name))).map(ToolsetConfig.init)
    }

    private static func toolsetConfigPath(_ name: String) -> String {
        "/api/tools/toolsets/\(component(name))/config"
    }

    /// Makes `provider` the toolset's backend (for the web toolset, for one
    /// capability). True when Hermes says it still needs a Nous sign-in.
    func selectProvider(toolset: String, provider: String, capability: String? = nil) async throws -> Bool {
        let answers = self.answers
        var body: [String: Any] = ["provider": provider]
        if let capability { body["capability"] = capability }
        let response = try await request(
            scoped("/api/tools/toolsets/\(Self.component(toolset))/provider"),
            method: "PUT",
            body: scopedBody(body)
        )
        await keepChange(KeptRoute.page(Self.toolsetConfigPath(toolset)), in: answers) {
            ToolsetConfig.choosing(provider, capability: capability, in: $0)
        }
        return response["needs_nous_auth"] as? Bool ?? false
    }

    /// The image or video backend's models, kept for its page to open on
    /// next time. The plugin's route (0.198.0) reads them the way the
    /// backend does and names an env var overriding the pick; before it,
    /// Hermes' own.
    func toolsetModels(name: String) async throws -> ToolsetModels {
        let route = KeptRoute.page(Self.toolsetModelsPath(name))
        do {
            return ToolsetModels(try await read(scoped(Self.pluginModelsPath(name)), keptAs: route, in: answers))
        } catch where Self.pluginModelsMissing(error) {
            return ToolsetModels(try await read(scoped(Self.toolsetModelsPath(name)), keptAs: route, in: answers))
        }
    }

    func keptToolsetModels(name: String) -> ToolsetModels? {
        answers?.kept(KeptRoute.page(Self.toolsetModelsPath(name))).map(ToolsetModels.init)
    }

    /// Makes `model` the image or video backend's model. The plugin saves
    /// it where the backend reads it (xAI's and DeepInfra's image backends
    /// read only a key of their own, which Hermes' route doesn't write).
    func selectToolsetModel(toolset: String, model: String) async throws {
        let answers = self.answers
        do {
            _ = try await request(scoped(Self.pluginModelsPath(toolset)), method: "PUT", body: ["model": model])
        } catch where Self.pluginModelsMissing(error) {
            _ = try await request(
                scoped("/api/tools/toolsets/\(Self.component(toolset))/model"),
                method: "PUT",
                body: scopedBody(["model": model])
            )
        }
        await keepChange(KeptRoute.page(Self.toolsetModelsPath(toolset)), in: answers) {
            ToolsetModels.choosing(model, in: $0)
        }
    }

    private static func toolsetModelsPath(_ name: String) -> String {
        "/api/tools/toolsets/\(component(name))/models"
    }

    private static func pluginModelsPath(_ name: String) -> String {
        "/api/plugins/conduit_push/media-models/\(component(name))"
    }

    /// A plugin without the route (before 0.198.0, or turned off), or a
    /// Hermes it can't read the catalog on: Hermes' own route answers.
    private static func pluginModelsMissing(_ error: Error) -> Bool {
        guard case DashboardTicketBridgeError.http(let status, _) = error else { return false }
        return [404, 405, 501].contains(status)
    }

    func terminalBackends() async throws -> [TerminalBackendOption] {
        TerminalBackendOption.list(
            from: try await read(scoped(KeptRoute.terminalBackends), keptAs: KeptRoute.terminalBackends, in: answers)
        )
    }

    func keptTerminalBackends() -> [TerminalBackendOption]? {
        answers?.kept(KeptRoute.terminalBackends).map(TerminalBackendOption.list(from:))
    }

    func selectTerminalBackend(_ backend: String) async throws {
        let answers = self.answers
        _ = try await request(
            scoped("/api/tools/terminal/backend"),
            method: "PUT",
            body: scopedBody(["backend": backend])
        )
        await keepChange(KeptRoute.terminalBackends, in: answers) {
            TerminalBackendOption.choosing(backend, in: $0)
        }
    }

    /// Saves an API key to the profile's `.env`, from `toolset`'s page,
    /// whose kept answer then shows it set. Conduit never reads keys back.
    func saveKey(_ key: String, value: String, toolset: String) async throws {
        let answers = self.answers
        _ = try await request(
            scoped("/api/env"),
            method: "PUT",
            body: scopedBody(["key": key, "value": value])
        )
        await keepChange(KeptRoute.page(Self.toolsetConfigPath(toolset)), in: answers) {
            ToolsetConfig.settingKey(key, in: $0)
        }
    }

    // MARK: Connectors

    /// True when this read put a fresh list in place.
    @discardableResult
    func loadConnectors() async -> Bool {
        let token = generation
        connectorsEpoch &+= 1
        let epoch = connectorsEpoch
        async let serversResponse = read(scoped(KeptRoute.servers), keptAs: KeptRoute.servers, in: answers) {
            Self.keptJSON(ConnectorServer.list(from: $0).map(\.keptCopy), under: "servers")
        }
        async let catalogResponse = try? read(scoped(KeptRoute.connectorCatalog), keptAs: KeptRoute.connectorCatalog, in: answers) {
            Self.keptJSON(ConnectorCatalogEntry.list(from: $0), under: "entries")
        }
        do {
            let servers = ConnectorServer.list(from: try await serversResponse)
            let catalog = await catalogResponse
            guard token == generation, epoch == connectorsEpoch else { return false }
            self.servers = servers
            connectorsShownEpoch = epoch
            // A catalog read that fails keeps the catalog shown: a kept one
            // asks again when the tab next shows.
            if let catalog {
                connectorCatalog = ConnectorCatalogEntry.list(from: catalog)
                showsKept.remove(.connectorCatalog)
            }
            connectorsError = nil
            showsKept.remove(.connectors)
            let names = Set(servers.map(\.name))
            probes = probes.filter { names.contains($0.key) }
        } catch {
            _ = await catalogResponse
            guard token == generation, epoch == connectorsEpoch else { return false }
            // A read cut off under it isn't the list failing: read again next time.
            guard !(error is CancellationError) else { return false }
            connectorsError = UserFacingError.message(for: error)
            connectorsLoaded = true
            return false
        }
        connectorsLoaded = true
        return true
    }

    /// Tests every server that's on and hasn't been tested lately, a few at a
    /// time: each test starts the server on the host. Only servers Hermes
    /// listed: kept ones aren't tested until it answers.
    func probeServers(force: Bool = false) async {
        guard !showsKept.contains(.connectors) else { return }
        let now = Date()
        let due = servers.filter { server in
            guard server.enabled, !probing.contains(server.name) else { return false }
            guard !force, let probe = probes[server.name] else { return true }
            return now.timeIntervalSince(probe.checkedAt) > Self.probeLifetime
        }
        var pending = due[...]
        // The list may have gone while it was still reading the servers.
        guard !Task.isCancelled else { return }
        // These names are this profile's: after a switch none of them is
        // tested on the other one, whose server may share a name.
        let token = generation
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                guard let next = pending.popFirst() else { break }
                group.addTask { await self.probe(next.name, generation: token) }
            }
            while await group.next() != nil {
                // Leaving the list starts no more tests; the ones running
                // finish (see probe).
                if !Task.isCancelled, token == generation, let next = pending.popFirst() {
                    group.addTask { await self.probe(next.name, generation: token) }
                }
            }
        }
    }

    /// `expected`: the profile and dashboard the name was picked on; after
    /// a switch the test isn't sent.
    func probe(_ name: String, generation expected: Int? = nil) async {
        if let expected, expected != generation { return }
        // Each test starts the server on the host: one at a time.
        guard !probing.contains(name) else { return }
        let token = generation
        let entryEpoch = probeEpochs[name, default: 0]
        probing.insert(name)
        // The test runs to its answer even when the page that asked goes
        // away (opening a server from the list cancels the list's tests):
        // the host already started the server, and an interrupted test
        // isn't the server failing (#1570).
        // The path and the dashboard are taken together, now: a switch
        // while the task starts can't send this profile's test to another.
        let path = scoped("/api/mcp/servers/\(Self.component(name))/test")
        let requester = self.requester
        let test = Task { () -> ConnectorProbe in
            guard let requester else { throw CapabilitiesStoreError.notConnected }
            return ConnectorProbe(try await requester.requestJSON(
                path: path,
                method: "POST",
                body: nil,
                timeoutMilliseconds: 60_000,
                maxResponseBytes: DataURLLimits.maxJSONResponseBytes
            ))
        }
        let probe: ConnectorProbe?
        do {
            probe = try await test.value
        } catch is CancellationError {
            // Cancelled under the test (the dashboard went away): no result,
            // so it's tested again next time rather than shown as failed.
            probe = nil
        } catch {
            probe = ConnectorProbe(failure: UserFacingError.message(for: error))
        }
        guard token == generation else { return }
        probing.remove(name)
        guard entryEpoch == probeEpochs[name, default: 0] else {
            // Saved while this ran: test what's there now.
            if servers.first(where: { $0.name == name })?.enabled == true { await self.probe(name) }
            return
        }
        if let probe { probes[name] = probe }
    }

    func setServerEnabled(_ name: String, enabled: Bool) async throws {
        let token = generation
        let answers = self.answers
        guard let index = servers.firstIndex(where: { $0.name == name }) else { return }
        connectorsEpoch &+= 1
        servers[index].enabled = enabled
        do {
            _ = try await request(
                scoped("/api/mcp/servers/\(Self.component(name))/enabled"),
                method: "PUT",
                body: scopedBody(["enabled": enabled])
            )
        } catch {
            if token == generation, let index = servers.firstIndex(where: { $0.name == name }) {
                connectorsEpoch &+= 1
                servers[index].enabled = !enabled
            }
            if token == generation { await readKeptServersAgain() }
            throw error
        }
        await keepChange(KeptRoute.servers, list: "servers", field: "enabled", to: enabled, in: answers) {
            $0["name"] as? String == name
        }
        guard token == generation else { return }
        let kept = Date()
        await readKeptServersAgain()
        if enabled {
            // Unless reading the kept list again just tested it.
            // The re-read may have outlasted a switch: the test then goes
            // nowhere.
            if (probes[name]?.checkedAt ?? .distantPast) < kept { await probe(name, generation: token) }
        } else {
            probes[name] = nil
        }
    }

    /// After a change made here, a list still showing its kept copy reads
    /// the servers again, since the read on its way was asked before the
    /// change and no longer commits, and tests them once Hermes lists them.
    private func readKeptServersAgain() async {
        let token = generation
        guard showsKept.contains(.connectors) else { return }
        await loadConnectors()
        if token == generation { await probeServers() }
    }

    /// The profile's `mcp_servers` as written in config.yaml: defaults not
    /// merged and `${NAME}` references not expanded, so keys kept in .env
    /// show as their names. Read from the dashboard and profile given, so a
    /// save reads and writes the same ones.
    private static func configuredServers(
        _ requester: any DashboardJSONRequester,
        profile: String
    ) async throws -> [String: Any] {
        let config = try await requester.requestJSON(
            path: DashboardPath.withProfile("/api/config?include_defaults=false", profile: profile),
            method: "GET",
            body: nil,
            timeoutMilliseconds: 30_000,
            maxResponseBytes: DataURLLimits.maxJSONResponseBytes
        )
        return config["mcp_servers"] as? [String: Any] ?? [:]
    }

    /// One server's entry, to edit. Read in turn with config saves, so a
    /// switch flipped just before shows in it.
    func serverConfig(_ name: String) async throws -> [String: Any] {
        guard let requester else { throw CapabilitiesStoreError.notConnected }
        let profile = self.profile
        return try await ProfileConfigWriteQueue.runThrowing {
            guard let entry = try await Self.configuredServers(requester, profile: profile)[name] as? [String: Any] else {
                throw ConnectorServerEdit.Problem.gone(name)
            }
            return entry
        }
    }

    /// Saves an edited server, renamed or not. The map is read again and
    /// written back in one turn of the config queue, so a save elsewhere
    /// can't land between them and be undone, and both go to the dashboard
    /// and profile the editor opened on: after a switch nothing is written.
    /// Hermes checks the entry and says what it refused.
    func saveServer(
        original: String,
        loaded: [String: Any],
        name: String,
        entry: [String: Any],
        openedOn: Int
    ) async throws {
        let token = generation
        // The editor read its entry before this: a switch since then would
        // write that profile's entry into this one.
        guard token == openedOn else { throw CapabilitiesStoreError.profileChanged }
        guard let requester else { throw CapabilitiesStoreError.notConnected }
        let profile = self.profile
        let answers = self.answers
        try await ProfileConfigWriteQueue.runThrowing {
            guard token == self.generation else { throw CapabilitiesStoreError.profileChanged }
            let servers = try ConnectorServerEdit.replacing(
                in: try await Self.configuredServers(requester, profile: profile),
                original: original,
                loaded: loaded,
                name: name,
                entry: entry
            )
            guard token == self.generation else { throw CapabilitiesStoreError.profileChanged }
            do {
                _ = try await requester.requestJSON(
                    path: DashboardPath.withProfile("/api/mcp/servers", profile: profile),
                    method: "PUT",
                    body: DashboardPath.bodyWithProfile(["servers": servers], profile: profile),
                    timeoutMilliseconds: 30_000,
                    maxResponseBytes: DataURLLimits.maxJSONResponseBytes
                )
            } catch DashboardTicketBridgeError.http(let status, _) where status == 404 || status == 405 {
                throw CapabilitiesStoreError.editUnsupported
            }
        }
        // Hermes' answer brings the edit: a read asked before the save
        // isn't kept after it (#1533).
        answers?.noteWrite(KeptRoute.servers)
        answers?.noteWrite(KeptRoute.connectorCatalog)
        // Saved on the host; what's showing now is another profile's.
        guard token == generation else { return }
        probes[original] = nil
        probes[name] = nil
        // A test of the old entry still running is discarded and run again.
        probeEpochs[original, default: 0] &+= 1
        probeEpochs[name, default: 0] &+= 1
        let before = servers.first { $0.name == original }
        let wasKept = showsKept.contains(.connectors)
        let mine = connectorsEpoch &+ 1
        let reloaded = await loadConnectors()
        guard token == generation else { return }
        // A reload that failed, was cut off or was overtaken before a newer
        // one landed leaves the list from before the save: show the saved
        // server there, so a renamed page doesn't read as removed and the
        // re-test goes by the saved entry. A newer read that landed is fresh.
        let fresh = reloaded || connectorsShownEpoch > mine
        if !fresh || !servers.contains(where: { $0.name == name }) {
            let saved = ConnectorServer.saved(name: name, entry: entry, replacing: before)
            // One row for it: the old name's place, any row already under
            // the saved name dropped.
            let at = servers.firstIndex { $0.name == original } ?? servers.firstIndex { $0.name == name }
            servers.removeAll { $0.name == original || $0.name == name }
            servers.insert(saved, at: min(at ?? servers.count, servers.count))
        }
        // Tested again in the background: the editor closes on the save. A
        // kept list Hermes' answer took the place of has its servers tested
        // now, as the tab's open would have, the saved one with them.
        // The tests start after this returns: a switch in between sends
        // none of them to the other profile or dashboard.
        if wasKept, !showsKept.contains(.connectors) {
            Task {
                guard token == generation else { return }
                await probeServers()
            }
        } else if servers.first(where: { $0.name == name })?.enabled == true {
            Task { await probe(name, generation: token) }
        }
    }

    /// A server Add Server just had Hermes write (`mcp.servers.add`, on the
    /// gateway, where Edit Bot adds its servers too). Hermes' list brings
    /// it, so a read asked before the add isn't kept after it; when that
    /// list can't be read, the server shows from its entry, as an edited
    /// one does. It's tested if it's on. `token` is the store's generation
    /// when Save was pressed: after a switch nothing here changes.
    func serverAdded(_ name: String, entry: [String: Any], generation token: Int) async {
        guard token == generation else { return }
        answers?.noteWrite(KeptRoute.servers)
        answers?.noteWrite(KeptRoute.connectorCatalog)
        probes[name] = nil
        probeEpochs[name, default: 0] &+= 1
        let wasKept = showsKept.contains(.connectors)
        let mine = connectorsEpoch &+ 1
        let reloaded = await loadConnectors()
        guard token == generation else { return }
        let fresh = reloaded || connectorsShownEpoch > mine
        if !fresh || !servers.contains(where: { $0.name == name }) {
            servers.removeAll { $0.name == name }
            servers.append(ConnectorServer.saved(name: name, entry: entry, replacing: nil))
        }
        // The tests start after this returns: a switch in between sends
        // none of them to the other profile or dashboard.
        if wasKept, !showsKept.contains(.connectors) {
            Task {
                guard token == generation else { return }
                await probeServers()
            }
        } else if servers.first(where: { $0.name == name })?.enabled == true {
            Task { await probe(name, generation: token) }
        }
    }

    func removeServer(_ name: String) async throws {
        let token = generation
        let answers = self.answers
        _ = try await request(scoped("/api/mcp/servers/\(Self.component(name))"), method: "DELETE")
        await keepChange(KeptRoute.servers, list: "servers", in: answers) { rows in
            rows.filter { ($0 as? [String: Any])?["name"] as? String != name }
        }
        await keepChange(KeptRoute.connectorCatalog, list: "entries", field: "installed", to: false, in: answers) {
            $0["name"] as? String == name
        }
        guard token == generation else { return }
        connectorsEpoch &+= 1
        servers.removeAll { $0.name == name }
        probes[name] = nil
        if let index = connectorCatalog.firstIndex(where: { $0.name == name }) {
            connectorCatalog[index].installed = false
        }
        await readKeptServersAgain()
    }

    /// Installs a catalog server with the keys it asks for; entries Hermes
    /// clones and builds run in the background and are waited on.
    @discardableResult
    func installConnector(_ entry: ConnectorCatalogEntry, env: [String: String]) async -> Bool {
        let token = generation
        let answers = self.answers
        connectorInstalls[entry.name] = .running
        do {
            let response = try await request(
                scoped("/api/mcp/catalog/install"),
                method: "POST",
                body: scopedBody(["name": entry.name, "env": env, "enable": true]),
                timeout: 60_000
            )
            if response["background"] as? Bool == true, let action = response["action"] as? String {
                let status = try await waitForAction(action, token: token)
                guard status.succeeded else {
                    guard token == generation else { return false }
                    connectorInstalls[entry.name] = .failed(status.failureReason ?? AppLocalization.string("The install didn't finish.", table: .bots))
                    return false
                }
            }
            // Its row comes with Hermes' answer: a read asked before the
            // install isn't kept after it. The kept catalog marks it
            // installed, as a removal unmarks it, so a read after it that
            // fails doesn't offer it again next time.
            answers?.noteWrite(KeptRoute.servers)
            await keepChange(KeptRoute.connectorCatalog, list: "entries", field: "installed", to: true, in: answers) {
                $0["name"] as? String == entry.name
            }
            guard token == generation else { return false }
            connectorInstalls[entry.name] = nil
            let wasKept = showsKept.contains(.connectors)
            await loadConnectors()
            guard token == generation else { return true }
            if wasKept {
                // Hermes' list took the kept one's place: its servers are
                // tested now, as the tab's open would have, the new one
                // with them.
                await probeServers()
            } else {
                await probe(entry.name, generation: token)
            }
            return true
        } catch {
            guard token == generation, !(error is CancellationError) else { return false }
            connectorInstalls[entry.name] = .failed(UserFacingError.message(for: error))
            return false
        }
    }

    func clearConnectorInstallFailure(_ name: String) {
        if case .failed = connectorInstalls[name] { connectorInstalls[name] = nil }
    }

    /// Sets a catalog connector's keys in the profile's `.env`, where its
    /// config reads them (`${VAR}`); the config stays as it is. Only the
    /// variables its catalog entry declares are written.
    /// `generation` is the store's when the user pressed Save: a switch to
    /// another dashboard or profile since, or mid-save, stops it, so no key
    /// is sent to the Hermes the user switched to.
    /// `saved` hears each key Hermes took, in order.
    func setConnectorKeys(
        _ name: String,
        _ values: [String: String],
        generation token: Int? = nil,
        saved: (String) -> Void = { _ in }
    ) async throws {
        let token = token ?? generation
        guard token == generation else { throw CapabilitiesStoreError.profileChanged }
        let declared = Set(connectorCatalog.first { $0.name == name }?.requiredEnv.map(\.name) ?? [])
        for (key, value) in values.sorted(by: { $0.key < $1.key }) where declared.contains(key) {
            guard token == generation else { throw CapabilitiesStoreError.profileChanged }
            _ = try await request(scoped("/api/env"), method: "PUT", body: scopedBody(["key": key, "value": value]))
            // A test already running read the old key: it runs again. A write
            // that lands after a switch leaves the new profile's tests alone.
            if token == generation { probeEpochs[name, default: 0] &+= 1 }
            saved(key)
        }
    }

    /// After a key save, the server is tested only if it's on: the list is
    /// read again from the host first, as Edit Server's save reads it, so a
    /// switch turned on another device meanwhile counts. A read that fails
    /// or is overtaken tests nothing rather than start the server on a stale
    /// list, and the old key's result is dropped, so the server shows as
    /// untested; a save that took no key tests nothing.
    func testAfterKeySave(_ name: String, savedAny: Bool = true, generation token: Int? = nil) async {
        let token = token ?? generation
        guard savedAny, token == generation else { return }
        let reloaded = await loadConnectors()
        guard token == generation else { return }
        guard reloaded else {
            probes[name] = nil
            return
        }
        guard servers.first(where: { $0.name == name })?.enabled == true else { return }
        await probe(name, generation: token)
    }

    // MARK: Plugins

    /// Reads the profile's plugins: Hermes' installed list, the profile's
    /// own list (what it has from the catalog) and, unless `catalog` is
    /// false, the catalog. A change to one profile's plugins leaves the
    /// catalog as it is, so it isn't read again after one: it's about 10 MB.
    func loadPlugins(catalog readsCatalog: Bool = true) async {
        let token = generation
        pluginsEpoch &+= 1
        let epoch = pluginsEpoch
        async let recordsRead: Void = loadPluginRecords()
        guard readsCatalog else {
            guard !pluginsSettling else {
                await recordsRead
                return
            }
            let hub: Result<[String: Any], Error>
            do { hub = .success(try await read(scoped(KeptRoute.plugins), keptAs: KeptRoute.plugins, in: answers)) } catch { hub = .failure(error) }
            showInstalledPlugins(hub, token: token, epoch: epoch)
            await recordsRead
            return
        }
        pluginCatalogEpoch &+= 1
        let catalogEpoch = pluginCatalogEpoch
        pluginCatalogRead &+= 1
        let catalogRead = pluginCatalogRead
        pluginCatalogLoading = true
        defer { if token == generation, catalogRead == pluginCatalogRead { pluginCatalogLoading = false } }
        // Right after a change Hermes' dashboard answers with the list it
        // kept from before it: the read once it lets go brings the list.
        let readsHub = !pluginsSettling
        async let hubResponse: [String: Any] = readsHub ? read(scoped(KeptRoute.plugins), keptAs: KeptRoute.plugins, in: answers) : [:]
        // The same for every profile: kept once per dashboard.
        async let catalogResponse = try? readPluginCatalog()
        // The installed list shows as soon as Hermes lists it: the catalog
        // (about 10 MB, ten seconds or more on a large host) follows on its
        // own rather than holding it (Eric, 2026-11-29).
        if readsHub {
            let hub: Result<[String: Any], Error>
            do { hub = .success(try await hubResponse) } catch { hub = .failure(error) }
            showInstalledPlugins(hub, token: token, epoch: epoch)
        }
        let catalog = await catalogResponse
        if token == generation, catalogRead == pluginCatalogRead, !Task.isCancelled {
            if catalog != nil { pluginCatalogFailed = false } else if catalogEpoch == pluginCatalogEpoch { pluginCatalogFailed = true }
        }
        // A catalog read that fails keeps the catalog shown: a kept one
        // asks again when the tab next shows. It shows without waiting for
        // the profile's own list, which marks it again when it answers.
        if token == generation, catalogEpoch == pluginCatalogEpoch, let catalog {
            showCatalog(PluginCatalogEntry.list(from: catalog))
            showsKept.remove(.pluginCatalog)
        }
        if token == generation, catalogRead == pluginCatalogRead { pluginCatalogLoading = false }
        await recordsRead
    }

    /// Shows Hermes' installed list, unless a switch or a newer read or
    /// change came first.
    private func showInstalledPlugins(_ response: Result<[String: Any], Error>, token: Int, epoch: Int) {
        do {
            let plugins = AgentPluginRow.list(from: try response.get())
            if token == generation, epoch == pluginsEpoch {
                self.plugins = plugins
                pendingInstalls = []
                pluginsError = nil
                showsKept.remove(.plugins)
                pluginsLoaded = true
                showCatalog()
            }
        } catch {
            // A read cut off by leaving the tab isn't a failure: the tab
            // asks again when it next shows, as the Connectors tab does.
            if token == generation, epoch == pluginsEpoch, !(error is CancellationError) {
                pluginsError = UserFacingError.message(for: error)
                pluginsLoaded = true
            }
        }
    }

    /// Reads the profile's own plugin list (`plugins.manage` `list`): what
    /// it has from the catalog, and the keys its plugins switch by. Hermes'
    /// catalog marks only what the default profile has. A read that fails
    /// keeps what was read.
    private func loadPluginRecords() async {
        guard let pluginManager else { return }
        let token = generation
        pluginRecordsEpoch &+= 1
        let epoch = pluginRecordsEpoch
        guard let answer = try? await pluginManager("list", profile, [:]),
              let records = PluginProfileRecords(answer),
              token == generation, epoch == pluginRecordsEpoch else { return }
        showRecords(records)
    }

    private func showRecords(_ records: PluginProfileRecords) {
        pluginRecords = records
        for name in pendingInstalls { showInstalledRow(of: name) }
        showCatalog()
    }

    /// Shows Hermes' catalog (`catalog`, or the one it last answered) with
    /// the profile's own installed and update marks.
    private func showCatalog(_ catalog: [PluginCatalogEntry]? = nil) {
        if let catalog { hermesPluginCatalog = catalog }
        let records = pluginRecords ?? PluginProfileRecords.fallback(profile: profile, installed: plugins)
        let next = records?.marking(hermesPluginCatalog) ?? hermesPluginCatalog
        if next != pluginCatalog { pluginCatalog = next }
    }

    /// The catalog entry an installed plugin came from, by the profile's
    /// install record when it has one.
    func catalogEntry(for plugin: AgentPluginRow) -> PluginCatalogEntry? {
        PluginCatalogEntry.entry(for: plugin, in: pluginCatalog, records: pluginRecords)
    }

    /// Reads the installed list again once Hermes' dashboard has let go of
    /// the one it kept from before a change (`hubSettleDelay`).
    private func settlePlugins() {
        pluginsSettle?.cancel()
        pluginsSettling = true
        let token = generation
        let delay = hubSettleDelay
        pluginsSettle = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, token == self.generation else { return }
            self.pluginsSettling = false
            await self.loadPlugins(catalog: false)
        }
    }

    /// The read after a change, now rather than once Hermes' dashboard
    /// lets go of its kept list (tests read what it brings).
    func settlePluginsNow() async {
        guard pluginsSettling else { return }
        pluginsSettle?.cancel()
        pluginsSettle = nil
        pluginsSettling = false
        await loadPlugins(catalog: false)
    }

    /// The catalog, the same for every profile and kept once per dashboard:
    /// the Conduit plugin's copy, or Hermes' own on a host without it.
    private func readPluginCatalog() async throws -> [String: Any] {
        let answers = dashboardAnswers
        let token = generation
        do {
            return try await read(
                KeptRoute.keptPluginCatalog,
                keptAs: KeptRoute.pluginCatalog,
                in: answers,
                keeping: Self.catalogToKeep
            )
        } catch {
            guard Self.readsHermesCatalog(after: error) else { throw error }
            // Another dashboard or profile since: its requester mustn't fill
            // this dashboard's kept copy.
            guard token == generation else { throw CancellationError() }
            return try await read(
                KeptRoute.pluginCatalog,
                keptAs: KeptRoute.pluginCatalog,
                in: answers,
                keeping: Self.catalogToKeep
            )
        }
    }

    /// The plugin's copy isn't there (an older plugin, no route), this
    /// Hermes builds its catalog another way (501), or the build failed
    /// (500): Hermes' own route may still answer, as on the desktop.
    static func readsHermesCatalog(after error: Error) -> Bool {
        guard case DashboardTicketBridgeError.http(let status, _) = error else { return false }
        return [404, 405, 500, 501].contains(status)
    }

    /// How long a kept entry's description runs.
    nonisolated static let keptCatalogDescriptionLength = 200

    /// What the phone keeps of the catalog, under its 2 MB cap for a kept
    /// answer (about 2,700 entries): what the list's cards draw, each
    /// description cut short. An entry's page fills in from Hermes' answer.
    nonisolated static func catalogToKeep(_ answer: [String: Any]) -> [String: Any] {
        let listKeys = ["name", "title", "tier", "installed", "update_available", "maintainer", "category", "image", "repo"]
        let entries = (answer["entries"] as? [Any] ?? []).compactMap { value -> [String: Any]? in
            guard let row = value as? [String: Any] else { return nil }
            var kept: [String: Any] = [:]
            for key in listKeys {
                guard let field = row[key] else { continue }
                if let text = field as? String, text.isEmpty { continue }
                kept[key] = field
            }
            if let description = row["description"] as? String, !description.isEmpty {
                kept["description"] = description.count > keptCatalogDescriptionLength
                    ? String(description.prefix(keptCatalogDescriptionLength - 1)) + "…"
                    : description
            }
            return kept
        }
        var kept: [String: Any] = ["entries": entries]
        if let removed = answer["removed"] { kept["removed"] = removed }
        if let generated = answer["generated_at"] { kept["generated_at"] = generated }
        return kept
    }

    /// Hermes' plugin actions, for the profile on screen: every bot installs,
    /// switches, updates and removes its own plugins (its profile's plugins
    /// folder) through `plugins.manage`, since Hermes' dashboard routes act
    /// on the dashboard's own (default) profile whatever profile asks (Eric,
    /// 2026-12-12: installed on Furina, missing on Nahida).
    /// A change makes Hermes rewrite the profile's config (its plugin
    /// switches), so it waits its turn with every other config save, as the
    /// dashboard routes did: a save that read the config before it would
    /// otherwise write the old switches back. One still waiting when the
    /// dashboard or profile switches is never sent: the manager would send
    /// it to the dashboard switched to. A refusal Hermes answers as
    /// `ok: false` (a scan that held it back) throws with Hermes' reason; a
    /// consent an update asks for is the caller's to read.
    private func managePlugins() throws -> PluginManager {
        guard let pluginManager else { throw CapabilitiesStoreError.notConnected }
        let token = generation
        return { [weak self] action, profile, params in
            let response = try await ProfileConfigWriteQueue.runThrowing {
                guard let self, token == self.generation else { throw CancellationError() }
                // An update stops with its bot. A switch, install or removal
                // pressed before the page closed still goes to the bot it was for.
                guard action != "update" || self.isOpen() else { throw CancellationError() }
                return try await pluginManager(action, profile, params)
            }
            if response["ok"] as? Bool == false, !(action == "update" && response["consent_required"] as? Bool == true) {
                throw Self.refusal(response)
            }
            return response
        }
    }

    /// Hermes' own reason for refusing a plugin action.
    private static func refusal(_ response: [String: Any]) -> CapabilitiesStoreError {
        .declined(
            (response["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? AppLocalization.string("Hermes didn't make the change.", table: .bots)
        )
    }

    /// The key Hermes switches a plugin by: its row's in the profile's own
    /// list (names collide across category folders), else its name.
    private func pluginKey(_ plugin: AgentPluginRow) -> String {
        pluginRecords?.keys[plugin.name] ?? pluginRecords?.keys[plugin.folderName] ?? plugin.name
    }

    /// Turns a plugin on or off. Turning one on loads it live when the
    /// gateway answers; turning one off always waits for a restart.
    func setPluginEnabled(_ plugin: AgentPluginRow, enabled: Bool) async throws {
        let manage = try managePlugins()
        let token = generation, profile = profile
        let answers = self.answers
        pluginBusy.insert(plugin.name)
        defer { if token == generation { pluginBusy.remove(plugin.name) } }
        let response: [String: Any]
        do {
            response = try await manage("toggle", profile, ["key": pluginKey(plugin), "enable": enabled])
        } catch {
            // Refused: a list still showing its kept copy reads again, as
            // after a switch Hermes took.
            if token == generation, showsKept.contains(.plugins) { await loadPlugins() }
            throw error
        }
        let landed = ContinuousClock.now
        let status = enabled ? "enabled" : "disabled"
        await keepChange(KeptRoute.plugins, list: "plugins", field: "runtime_status", to: status, in: answers) {
            $0["name"] as? String == plugin.name
        }
        guard token == generation else { return }
        if let index = plugins.firstIndex(where: { $0.name == plugin.name }) {
            pluginsEpoch &+= 1
            plugins[index].runtimeStatus = status
        }
        if response["restart_required"] as? Bool == true {
            pluginsWaitForRestart(since: landed)
        }
        // The list is read again once Hermes' dashboard lets go of the one
        // it kept, a kept copy's too: the read on its way was asked before
        // the switch and no longer commits.
        settlePlugins()
    }

    /// Sets `field` in the kept rows of the route's list (under `key`) that
    /// `matches`, as Hermes took a change.
    private func keepChange(
        _ route: String,
        list key: String,
        field: String,
        to value: Any,
        in answers: KeptAnswers?,
        where matches: ([String: Any]) -> Bool
    ) async {
        await keepChange(route, list: key, in: answers) { rows in
            rows.map { row -> Any in
                guard var row = row as? [String: Any], matches(row) else { return row }
                row[field] = value
                return row
            }
        }
    }

    /// Changes the kept rows of the route's list (under `key`) as Hermes
    /// took a change, and keeps the list over any read asked before it, so
    /// the tab opens on the change next time (#1533). In the answers the
    /// change was made under, the profile's or, for a list kept once per
    /// dashboard, the dashboard's, taken before it went out: a switch while
    /// it was out neither loses it nor keeps it for the profile switched to.
    private func keepChange(
        _ route: String,
        list key: String,
        in answers: KeptAnswers?,
        rows change: ([Any]) -> [Any]
    ) async {
        guard let answers else { return }
        guard var kept = answers.kept(route), let rows = kept[key] as? [Any] else {
            // Nothing kept to change: the write counts all the same.
            answers.noteWrite(route)
            return
        }
        kept[key] = change(rows)
        _ = try? await answers.keep(route, true, { [kept] in kept })
    }

    /// Changes a page's kept answer as Hermes took a change, as the list
    /// form does a list's rows: so the page opens on the change next time,
    /// and shows it should the read after the change fail (#1533).
    private func keepChange(
        _ route: String,
        in answers: KeptAnswers?,
        answer change: ([String: Any]) -> [String: Any]
    ) async {
        guard let answers else { return }
        guard let kept = answers.kept(route) else {
            answers.noteWrite(route)
            return
        }
        let changed = change(kept)
        _ = try? await answers.keep(route, true, { changed })
    }

    /// Marks the catalog entries `matches` picks installed or not, with no
    /// update waiting, in the kept catalog and, unless a switch came first,
    /// the one shown, as Hermes took an update or removal. The catalog hides
    /// an installed entry, so a removal whose read fails still offers the
    /// plugin again (#1533).
    private func markCatalog(
        installed: Bool,
        token: Int,
        in answers: KeptAnswers?,
        where matches: (_ name: String, _ installed: Bool) -> Bool
    ) async {
        await keepCatalog(installed: installed, in: answers, where: matches)
        guard token == generation else { return }
        pluginsEpoch &+= 1
        pluginCatalogEpoch &+= 1
        for index in hermesPluginCatalog.indices where matches(hermesPluginCatalog[index].name, hermesPluginCatalog[index].installed) {
            hermesPluginCatalog[index].installed = installed
            hermesPluginCatalog[index].updateAvailable = false
        }
        showCatalog()
    }

    /// The kept catalog's side of `markCatalog`, over any catalog read asked
    /// before the change. On the default profile an install marks the
    /// catalog shown too; on another, the profile's own list marks it.
    private func keepCatalog(
        installed: Bool,
        in answers: KeptAnswers?,
        where matches: (_ name: String, _ installed: Bool) -> Bool
    ) async {
        await keepChange(KeptRoute.pluginCatalog, list: "entries", in: answers) { rows in
            rows.map { row -> Any in
                guard var row = row as? [String: Any], let name = row["name"] as? String,
                      matches(name, row["installed"] as? Bool ?? false) else { return row }
                row["installed"] = installed
                row["update_available"] = false
                return row
            }
        }
    }

    func updatePlugin(_ plugin: AgentPluginRow, acceptCapabilities: Bool = false) async throws -> PluginUpdateOutcome {
        let manage = try managePlugins()
        let token = generation, profile = profile
        let answers = self.answers, dashboardAnswers = self.dashboardAnswers
        pluginBusy.insert(plugin.name)
        defer { if token == generation { pluginBusy.remove(plugin.name) } }
        let source = catalogEntry(for: plugin)?.name
        var params: [String: Any] = ["name": plugin.folderName]
        if acceptCapabilities { params["accept_capabilities"] = true }
        let response = try await manage("update", profile, params)
        let landed = ContinuousClock.now
        if response["consent_required"] as? Bool == true {
            let lines = (response["delta_lines"] as? [Any])?.compactMap { $0 as? String } ?? []
            return .needsConsent(lines: lines.isEmpty ? [response["error"] as? String ?? ""].filter { !$0.isEmpty } : lines)
        }
        let updated = response["unchanged"] as? Bool != true
        if updated {
            // Its new version comes with Hermes' answer: a read asked before
            // the update isn't kept after it.
            answers?.noteWrite(KeptRoute.plugins)
            // The catalog's own marks are the default profile's, kept once
            // per dashboard: another profile's update leaves them.
            if profile == "default" {
                await markCatalog(installed: true, token: token, in: dashboardAnswers) { name, installed in
                    name == source || PluginCatalogEntry.isSource(named: name, installed: installed, of: plugin)
                }
            }
        }
        // A profile or dashboard switch discards the answer.
        guard token == generation else { throw CancellationError() }
        guard updated else { return .upToDate }
        if let source {
            pluginRecords?.updates.remove(source)
            showCatalog()
        }
        // A git pull reports no activation: the gateway loads the new code on
        // its next start.
        let restart = response["restart_required"] as? Bool ?? true
        if restart { pluginsWaitForRestart(since: landed) }
        settlePlugins()
        await loadPluginRecords()
        return .updated(restartRequired: restart)
    }

    func removePlugin(_ plugin: AgentPluginRow) async throws {
        let manage = try managePlugins()
        let token = generation, profile = profile
        let answers = self.answers, dashboardAnswers = self.dashboardAnswers
        pluginBusy.insert(plugin.name)
        defer { if token == generation { pluginBusy.remove(plugin.name) } }
        let source = catalogEntry(for: plugin)?.name
        _ = try await manage("remove", profile, ["name": plugin.folderName])
        let landed = ContinuousClock.now
        // Kept without it, over any read asked before the removal.
        await keepChange(KeptRoute.plugins, list: "plugins", in: answers) { rows in
            rows.filter { ($0 as? [String: Any])?["name"] as? String != plugin.name }
        }
        if profile == "default" {
            await markCatalog(installed: false, token: token, in: dashboardAnswers) { name, installed in
                name == source || PluginCatalogEntry.isSource(named: name, installed: installed, of: plugin)
            }
        }
        guard token == generation else { return }
        pluginsEpoch &+= 1
        plugins.removeAll { $0.name == plugin.name }
        pluginRecords?.forget(plugin, source: source)
        showCatalog()
        // Hermes can't unload a plugin while the gateway runs.
        pluginsWaitForRestart(since: landed)
        settlePlugins()
        await loadPluginRecords()
    }

    func installPlugin(_ entry: PluginCatalogEntry) async throws -> PluginInstallOutcome {
        let manage = try managePlugins()
        let token = generation, profile = profile
        let answers = self.answers, dashboardAnswers = self.dashboardAnswers
        pluginBusy.insert(entry.name)
        defer { if token == generation { pluginBusy.remove(entry.name) } }
        let response = try await manage("install", profile, ["catalog_name": entry.name, "enable": true])
        let landed = ContinuousClock.now
        let missing = (response["missing_env"] as? [Any])?.compactMap { value -> String? in
            if let name = value as? String { return name }
            return (value as? [String: Any])?["name"] as? String
        } ?? []
        let restart = response["restart_required"] as? Bool ?? false
        let outcome = PluginInstallOutcome(
            name: response["plugin_name"] as? String ?? entry.displayName,
            missingEnv: missing,
            restartRequired: restart
        )
        // Its row comes with Hermes' answer: a read asked before the
        // install isn't kept after it.
        answers?.noteWrite(KeptRoute.plugins)
        if profile == "default" {
            await keepCatalog(installed: true, in: dashboardAnswers) { name, _ in name == entry.name }
        }
        guard token == generation else { return outcome }
        if restart { pluginsWaitForRestart(since: landed) }
        pluginRecords?.have.insert(entry.name)
        // Without the profile's own list, the default profile's catalog
        // marks stand: they take the install too.
        if profile == "default", let index = hermesPluginCatalog.firstIndex(where: { $0.name == entry.name }) {
            pluginCatalogEpoch &+= 1
            hermesPluginCatalog[index].installed = true
        }
        showCatalog()
        // A list Hermes read before the install doesn't list it.
        pluginsEpoch &+= 1
        pendingInstalls.insert(entry.name)
        settlePlugins()
        await loadPluginRecords()
        return outcome
    }

    /// Lists a plugin just installed from catalog entry `name` from the profile's own
    /// list, until Hermes' dashboard, which keeps its list a few seconds,
    /// lists it too.
    private func showInstalledRow(of name: String) {
        guard let records = pluginRecords,
              let row = records.rows.first(where: { records.source[$0.name] == name || $0.name == name }),
              row.isListed, !plugins.contains(where: { $0.name == row.name }) else { return }
        // No epoch bump: the install already fenced the reads asked before
        // it, and a read of Hermes' list asked since is newer than this row.
        plugins = (plugins + [row]).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
