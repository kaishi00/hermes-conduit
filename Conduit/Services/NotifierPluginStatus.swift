import Foundation
import os

/// What the host's Conduit notifier plugin serves, from its capabilities
/// route (plugin 0.4+). Conduit uses it to nudge an update when a feature it
/// relies on is missing, instead of finding out when the feature is used.
struct NotifierPluginStatus: Equatable {
    enum State: Equatable {
        /// Not asked yet, or the host couldn't answer.
        case unknown
        /// The route is missing: the plugin is older than 0.4 or isn't installed.
        case predatesCapabilities
        case reported(version: String?, capabilities: Set<String>)
    }

    static let path = "/api/plugins/conduit_push/capabilities"

    /// Plugin features Conduit uses, by the plugin's capability id. Must match
    /// ROUTE_CAPABILITIES in hermes-conduit-notifier's dashboard/api/capabilities.py.
    static let usedCapabilities = [
        "session-takeover",
        "voice-sessions",
        "voice-tags",
        "voice-summary",
        "personality",
        "memory",
        "web-search",
        "gemini-live",
        "qwen-live",
        "gpt-live",
        "grok-live",
        "e2e-notifications",
        "desktop-views",
        "hermes-calls",
        DashboardPath.dashboardProfilesCapability,
        // "watch-chats" is left out on purpose: only Watch calls use it, and
        // they fall back to the phone without it, so it's no reason to nag.
    ]

    /// What a plugin 0.24+ adds to its report: which version this dashboard
    /// process is actually running, since Hermes imports the plugin's routes
    /// once and a `hermes plugins update` only changes the files on disk.
    struct Runtime: Equatable {
        /// The version the dashboard process imported.
        var loadedVersion: String?
        /// The files on disk are another version than the running one.
        var restartNeeded: Bool
        /// New with every dashboard process.
        var bootID: String?
        /// The host keeps a disbanded room's hidden sessions
        /// (cleanup_disbanded_rooms: off, notifier #443), so Disband's
        /// warning doesn't say they're deleted.
        var roomChatsKept = false
        /// What the plugin can't do on this Hermes right now (plugin
        /// 0.177.16+, its `degraded` codes; notifier issue 834), which only
        /// the host's log said before. Settings > Conduit plugin shows a
        /// line for each (`degradedText`).
        var degraded: [String] = []
        /// The dashboard's password sign-ins end each time it restarts:
        /// Hermes' password sign-in has no `dashboard.basic_auth.secret`, so
        /// it signs sessions with a key made per dashboard process (plugin
        /// 0.193.6+). The sign-in screen says why it asks again.
        var signInEndsOnRestart = false
        /// Why it couldn't save a secret (`sign_in_ends_on_restart_reason`,
        /// notifier issue 3662's half): "env" when the
        /// HERMES_DASHBOARD_BASIC_AUTH_SECRET Hermes uses over config.yaml is
        /// set but unusable, "unsaved" for anything else. Nil from an older
        /// plugin, or when sign-ins don't end.
        var signInEndsOnRestartReason: String?
    }

    /// The plugin version this Conduit build was made against: the least it
    /// offers, even when GitHub can't be reached for the latest
    /// (`latestVersion`).
    static let recommendedVersion = "0.48.0"

    /// The plugin version on notifier main when this build was archived
    /// (scripts/stamp-plugin-version.py): the stable version a build asks
    /// for by default, so each build moves it forward. Nil for a Run or CI
    /// build, or when GitHub couldn't be reached at archive time.
    static let archivedVersion = Bundle.main.object(forInfoDictionaryKey: "ConduitArchivedPluginVersion") as? String

    /// Where Hermes installs it from (`hermes plugins install …`).
    static let repository = "kaishi00/hermes-conduit-notifier"

    var state: State = .unknown
    /// The plugin's copy in Hermes' plugin list, read only while the
    /// capabilities route is missing. Nil when not read, or the host
    /// couldn't say.
    var hostCopy: HostCopy?

    enum HostCopy: Equatable {
        /// Hermes doesn't list the plugin.
        case missing
        /// Listed, older than 0.4 (or without a version): it predates the
        /// capabilities route, so an update brings it.
        case old
        /// Listed at 0.4 or newer, yet its routes don't answer: turned off,
        /// or installed after the dashboard started. Neither an install
        /// (Hermes refuses one over an existing copy) nor an update fixes
        /// it: turning it on and restarting the dashboard does
        /// (`isNotServed`).
        case notServed
    }

    /// The first plugin version that serves the capabilities route.
    static let capabilitiesVersion = "0.4.0"
    /// Nil until a plugin 0.24+ reports it.
    var runtime: Runtime?
    /// The plugin on its repository's main branch, when Conduit has read it
    /// (NotifierPluginLatestVersion.swift).
    var latestVersion: String?
    /// The stable plugin version (notifier main's channels.yaml), when read.
    /// It can raise the archived one between builds, never lower it.
    var stableVersion: String?
    /// This build's archived plugin version (`Self.archivedVersion`).
    var archivedVersion: String? = Self.archivedVersion
    /// The notice asks for every version on main; otherwise only up to the
    /// stable one (NotifierPluginNoticeChannel).
    var followsMain = true
    /// False: nothing asks for an update unprompted, only for the restart
    /// of one already on the host (NotifierPluginNoticeChannel.never).
    var asksToUpdate = true
    /// Which versions this host installs, as its plugin keeps it (plugin
    /// 0.340+). Nil when it doesn't say: an update there brings the newest.
    var hostChannel: NotifierPluginHostChannel?
    /// The host installs and upgrades the plugin itself (plugin 0.146.0+,
    /// `CONDUIT_PUSH_MANAGED`): nil when it doesn't say so, "" when it says
    /// nothing more, or who keeps it up to date. Then nothing offers an
    /// update, here or unprompted, and the host refuses one; a restart
    /// already waiting on it is still offered.
    var managedBy: String?

    var isManaged: Bool { managedBy != nil }

    /// A managed host put the new plugin there itself: an update there
    /// runs only the restarts (`NotifierPluginUpdater.restartOnly`). An
    /// install isn't an update and runs as one.
    func updateRunsOnlyRestarts(install: Bool) -> Bool { isManaged && !install }

    /// The version installed on disk, as the plugin reports it.
    var version: String? {
        if case .reported(let version, _) = state { return version }
        return nil
    }

    /// The version the dashboard is serving. Older plugins only report the
    /// version on disk, which is the best there is.
    var runningVersion: String? {
        runtime?.loadedVersion ?? (restartPending ? nil : version)
    }

    /// The plugin was updated on disk but the dashboard still runs the old
    /// one. A plugin that reports 0.24+ on disk without the running version
    /// is old code serving new files: every 0.24+ reports it.
    var restartPending: Bool {
        if let runtime { return runtime.restartNeeded }
        guard case .reported(let version, _) = state else { return false }
        return version != nil && !Self.isOlder(version, than: Self.runtimeReportingVersion)
    }

    /// The first plugin version that reports `loaded_version`.
    static let runtimeReportingVersion = "0.24.0"

    /// The plugin on the host is missing or older than one-tap updates
    /// (0.24), so the first update after installing a new Conduit build is a
    /// manual one. Not a 0.24+ on disk that the old process still serves:
    /// that one only needs its restart.
    var predatesOneTapUpdate: Bool {
        guard runtime == nil else { return false }
        switch state {
        case .unknown: return false
        case .predatesCapabilities: return true
        case .reported(let version, _): return Self.isOlder(version, than: Self.runtimeReportingVersion)
        }
    }

    /// Installing it is the step: the capabilities route is missing and
    /// the host's list has no copy of it, or couldn't be read.
    /// Never on a host that manages the plugin: it installs it itself.
    var offersInstall: Bool {
        !isManaged && state == .predatesCapabilities && (hostCopy == .missing || hostCopy == nil)
    }

    /// The host has a 0.4+ copy that this dashboard doesn't run: Conduit
    /// offers no install or update, only the steps that turn it on.
    var isNotServed: Bool {
        state == .predatesCapabilities && hostCopy == .notServed
    }

    /// Settings points at the plugin's page: an update or the install is
    /// asked for, a restart is left, or the copy on the host isn't running.
    var needsAttention: Bool {
        updateRecommended || restartPending || isNotServed
    }

    /// Worth offering an update: something Conduit uses is missing, or the
    /// plugin is older than the version an update brings. A plugin that
    /// is already new enough on disk only needs its restart. Settings >
    /// Conduit plugin offers it; the notice waits for `updateRecommended`.
    var updateAvailable: Bool {
        !isManaged && isUpdate(below: offeredVersion)
    }

    /// Worth asking for an update unprompted: the update notice, the
    /// Settings badge and Finish setting up. On the stable channel a newer
    /// plugin on main alone doesn't count; on Never nothing does but an
    /// install, since installing isn't updating.
    var updateRecommended: Bool {
        ((asksToUpdate && !isManaged) || offersInstall) && isUpdate(below: noticeVersion)
    }

    private func isUpdate(below target: String) -> Bool {
        switch state {
        case .unknown:
            return false
        case .predatesCapabilities:
            return !isNotServed
        case .reported(let version, _):
            let older = Self.isOlder(version, than: target)
            return restartPending ? older : (needsUpdate || older)
        }
    }

    /// The version an update brings: the stable one on a host that stays on
    /// it, else the latest plugin, or this build's floor when the latest
    /// isn't known or is older.
    var offeredVersion: String {
        heldVersion ?? newestVersion
    }

    /// The stable version this host stays on, or will once it's told: an
    /// update asked for before then doesn't go past it.
    var heldVersion: String? {
        switch hostChannel {
        case .stable(let version): return version
        case .unset: return followsMain ? nil : stableVersionToHold
        case .latest, nil: return nil
        }
    }

    private var newestVersion: String {
        // Not older also means readable: an unreadable version counts as older.
        guard let latestVersion, !Self.isOlder(latestVersion, than: floorVersion) else {
            return floorVersion
        }
        return latestVersion
    }

    /// The least an update brings: this build's recommended version, or the
    /// plugin it was archived with, which main had then.
    var floorVersion: String {
        guard let archivedVersion, !Self.isOlder(archivedVersion, than: Self.recommendedVersion) else {
            return Self.recommendedVersion
        }
        return archivedVersion
    }

    /// The version below which the notice asks for an update: every
    /// version on main, or on the stable channel the newer of the archived
    /// and stable ones (never below this build's floor, never above what an
    /// update brings).
    var noticeVersion: String {
        guard heldVersion == nil, hostChannel != .latest, !followsMain else { return offeredVersion }
        return Self.isOlder(newestVersion, than: stableTarget) ? newestVersion : stableTarget
    }

    private var stableTarget: String {
        guard let stableVersion, !Self.isOlder(stableVersion, than: floorVersion) else { return floorVersion }
        return stableVersion
    }

    /// The stable version to keep this host on: nil on a Run or CI build,
    /// which doesn't know the plugin it came with.
    var stableVersionToHold: String? { archivedVersion == nil ? nil : stableTarget }

    /// The choice Settings shows for this dashboard: the host's own where it
    /// keeps one, since another device may have made it. Never is only
    /// about this device's notices.
    func shownChannel(for choice: NotifierPluginNoticeChannel) -> NotifierPluginNoticeChannel {
        guard choice != .never else { return .never }
        switch hostChannel {
        case .stable: return .stableOnly
        case .latest: return .everyVersion
        case .unset, nil: return choice
        }
    }

    /// The version a "Not now" on the notice belongs to: the asked-for
    /// version, or for a restart the version waiting on disk, so the next
    /// update's restart asks again.
    var noticeDismissalVersion: String {
        guard restartPending, !updateRecommended, let version else { return noticeVersion }
        return version
    }

    /// Dotted numeric versions compared part by part ("0.9.1" < "0.10.0").
    /// An unreadable or missing version counts as older.
    static func isOlder(_ version: String?, than other: String) -> Bool {
        guard let version, let lhs = numericParts(version), let rhs = numericParts(other) else { return true }
        for index in 0..<max(lhs.count, rhs.count) {
            let left = index < lhs.count ? lhs[index] : 0
            let right = index < rhs.count ? rhs[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    private static func numericParts(_ version: String) -> [Int]? {
        let core = version.split(separator: "-", maxSplits: 1).first.map(String.init) ?? version
        let parts = core.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, !parts.contains(nil) else { return nil }
        return parts.compactMap { $0 }
    }

    /// Whether the plugin should be updated: it predates capability
    /// reporting, or it reports without a feature Conduit uses.
    var needsUpdate: Bool {
        switch state {
        case .unknown: return false
        case .predatesCapabilities: return true
        case .reported(_, let capabilities):
            return Self.usedCapabilities.contains { !capabilities.contains($0) }
        }
    }

    /// False only when the plugin reported its capabilities without this
    /// one. A plugin that predates reporting may still serve it.
    func mightSupport(_ capability: String) -> Bool {
        if case .reported(_, let capabilities) = state { return capabilities.contains(capability) }
        return true
    }

    /// True until the plugin says what it serves (offline, just connected)
    /// and once it reports this one, so what a screen kept from its routes
    /// may show meanwhile. Unlike `mightSupport`, a plugin that predates
    /// reporting, or isn't installed, rules it out.
    func mayServe(_ capability: String) -> Bool {
        switch state {
        case .unknown: return true
        case .predatesCapabilities: return false
        case .reported(_, let capabilities): return capabilities.contains(capability)
        }
    }

    /// The plugin version whose /voice-tools serves the location tool.
    static let locationVoiceVersion = "0.28.0"

    /// Whether the running plugin answers live voice reads of the location.
    /// Older ones serve /voice-tools with health only.
    var servesLocationVoice: Bool {
        reports("voice-tools") && !Self.isOlder(runningVersion, than: Self.locationVoiceVersion)
    }

    /// The plugin version that records a spoken answer to a question that
    /// waits past its turn (`work_propose` with its `id` and `answer`,
    /// notifier #977). Its rows are listed from 0.189.0.
    static let spokenQuestionAnswersVersion = "0.191.0"

    /// Whether a live call may be told the questions that wait on the user
    /// and to hand Hermes their spoken answer by id: only a plugin that
    /// records it (issue 2985). An older one would take the answer as a new
    /// request and leave the question open; the user answers by tap there.
    var recordsSpokenQuestionAnswers: Bool {
        !Self.isOlder(runningVersion, than: Self.spokenQuestionAnswersVersion)
    }

    /// Whether the running plugin takes `?conduit_profile=` on the routes
    /// that need the dashboard process (DashboardPath.conduitProfileParameter).
    var servesDashboardProfiles: Bool { reports(DashboardPath.dashboardProfilesCapability) }

    /// The query parameter that names the profile on those routes.
    var dashboardProfileParameter: String {
        servesDashboardProfiles ? DashboardPath.conduitProfileParameter : "profile"
    }

    /// The query parameter that names the profile on the plugin update
    /// (DashboardPath.updateDashboardProfilesCapability).
    var updateProfileParameter: String {
        reports(DashboardPath.updateDashboardProfilesCapability) ? DashboardPath.conduitProfileParameter : "profile"
    }

    /// The query parameter that names the profile on Linked Rooms' new
    /// drafts and room setup (DashboardPath.roomDashboardProfilesCapability).
    var roomDashboardProfileParameter: String {
        reports(DashboardPath.roomDashboardProfilesCapability) ? DashboardPath.conduitProfileParameter : "profile"
    }

    /// True only when the plugin reported this capability.
    func reports(_ capability: String) -> Bool {
        if case .reported(_, let capabilities) = state { return capabilities.contains(capability) }
        return false
    }

    static func state(from response: [String: Any]) -> State {
        guard response["ok"] as? Bool == true, let capabilities = response["capabilities"] as? [String] else {
            return .unknown
        }
        return .reported(version: response["version"] as? String, capabilities: Set(capabilities))
    }

    /// What the plugin calls its Hermes (plugin 0.188+): the main bot's
    /// name, else the host's. Nil when it doesn't say.
    static func hermesName(from response: [String: Any]) -> String? {
        guard response["ok"] as? Bool == true,
              let name = (response["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        return name
    }

    /// The Hermes install's id (plugin 0.297+), as the plugin hashes it:
    /// nil from an older plugin, or anything else.
    static func hermesID(from response: [String: Any]) -> String? {
        guard response["ok"] as? Bool == true, let id = response["hermes_id"] as? String,
              id.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil else { return nil }
        return id
    }

    static func runtime(from response: [String: Any]) -> Runtime? {
        guard response["ok"] as? Bool == true, response.keys.contains("loaded_version") else { return nil }
        return Runtime(
            loadedVersion: response["loaded_version"] as? String,
            restartNeeded: response["restart_needed"] as? Bool ?? false,
            bootID: response["boot_id"] as? String,
            roomChatsKept: response["room_chats_kept"] as? Bool == true,
            degraded: degraded(from: response),
            signInEndsOnRestart: response["sign_in_ends_on_restart"] as? Bool == true,
            signInEndsOnRestartReason: response["sign_in_ends_on_restart"] as? Bool == true
                ? (response["sign_in_ends_on_restart_reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                : nil
        )
    }

    /// The plugin's `degraded` codes in its order, each once: they are
    /// the rows' identities in Settings.
    private static func degraded(from response: [String: Any]) -> [String] {
        var seen = Set<String>()
        return (response["degraded"] as? [Any] ?? []).compactMap { $0 as? String }.filter { seen.insert($0).inserted }
    }

    /// Who manages the plugin on each saved dashboard's host, as it last
    /// said, kept across launches: a first read that finds the route missing
    /// still knows the host manages it.
    enum Remembered {
        static let key = "notifierPluginManagedBy"

        static func managedBy(for dashboardID: UUID?, in defaults: UserDefaults) -> String? {
            guard let dashboardID else { return nil }
            return (defaults.dictionary(forKey: key) as? [String: String])?[dashboardID.uuidString]
        }

        static func remember(_ managedBy: String?, for dashboardID: UUID?, in defaults: UserDefaults) {
            guard let dashboardID else { return }
            var all = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
            guard all[dashboardID.uuidString] != managedBy else { return }
            all[dashboardID.uuidString] = managedBy
            defaults.set(all, forKey: key)
        }

        static let signInEndsOnRestartKey = "notifierPluginSignInEndsOnRestart"

        /// Whether the dashboard's plugin last said its password sign-ins
        /// end on each restart (`Runtime.signInEndsOnRestart`), kept across
        /// launches: the sign-in screen asks after the session is gone,
        /// when the plugin can't be read. Stored as the ids of the dashboards
        /// that said yes: a no needs no record.
        static func signInEndsOnRestart(for dashboardID: UUID?, in defaults: UserDefaults) -> Bool {
            guard let dashboardID else { return false }
            return (defaults.stringArray(forKey: signInEndsOnRestartKey) ?? []).contains(dashboardID.uuidString)
        }

        static let signInEndsOnRestartReasonKey = "notifierPluginSignInEndsOnRestartReason"

        /// Why, as the plugin last said with it (`Runtime.signInEndsOnRestartReason`),
        /// kept the same way: by dashboard, only while sign-ins end.
        static func signInEndsOnRestartReason(for dashboardID: UUID?, in defaults: UserDefaults) -> String? {
            guard let dashboardID, signInEndsOnRestart(for: dashboardID, in: defaults) else { return nil }
            return (defaults.dictionary(forKey: signInEndsOnRestartReasonKey) as? [String: String])?[dashboardID.uuidString]
        }

        static func remember(signInEndsOnRestart: Bool, reason: String? = nil, for dashboardID: UUID?, in defaults: UserDefaults) {
            guard let dashboardID else { return }
            var reasons = defaults.dictionary(forKey: signInEndsOnRestartReasonKey) as? [String: String] ?? [:]
            let keptReason = signInEndsOnRestart ? reason : nil
            if reasons[dashboardID.uuidString] != keptReason {
                reasons[dashboardID.uuidString] = keptReason
                defaults.set(reasons, forKey: signInEndsOnRestartReasonKey)
            }
            var all = defaults.stringArray(forKey: signInEndsOnRestartKey) ?? []
            guard all.contains(dashboardID.uuidString) != signInEndsOnRestart else { return }
            if signInEndsOnRestart {
                all.append(dashboardID.uuidString)
            } else {
                all.removeAll { $0 == dashboardID.uuidString }
            }
            defaults.set(all, forKey: signInEndsOnRestartKey)
        }

        static let capabilitiesKey = "notifierPluginCapabilities"

        /// What the dashboard's plugin last reported serving, so Settings
        /// lists its pages from the start of a switch instead of adding
        /// them, and moving the rows below, once the plugin answers.
        static func capabilities(for dashboardID: UUID?, in defaults: UserDefaults) -> Set<String> {
            guard let dashboardID,
                  let all = defaults.dictionary(forKey: capabilitiesKey) as? [String: [String]] else { return [] }
            return Set(all[dashboardID.uuidString] ?? [])
        }

        /// Kept from each answer that says what the plugin serves; one
        /// without the route forgets it.
        static func remember(_ state: State, for dashboardID: UUID?, in defaults: UserDefaults) {
            guard let dashboardID else { return }
            var all = defaults.dictionary(forKey: capabilitiesKey) as? [String: [String]] ?? [:]
            let kept: [String]?
            switch state {
            case .unknown: return
            case .predatesCapabilities: kept = nil
            case .reported(_, let capabilities): kept = capabilities.sorted()
            }
            guard all[dashboardID.uuidString] != kept else { return }
            all[dashboardID.uuidString] = kept
            defaults.set(all, forKey: capabilitiesKey)
        }
    }

    /// Who manages the plugin after a status read: what the capabilities
    /// route said, or, when it no longer answers (the plugin off or not
    /// loaded on the host), what it said last, so nothing installs over a
    /// copy the host pinned.
    static func managedBy(after state: State, reported: String?, before: String?) -> String? {
        state == .predatesCapabilities ? before : reported
    }

    /// Who manages the plugin, from the capabilities answer (`managedBy`).
    static func managedBy(from response: [String: Any]) -> String? {
        guard response["ok"] as? Bool == true, response["managed"] as? Bool == true else { return nil }
        let name = (response["managed_by"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(80))
        return String(kept)
    }

    /// Hermes' list of installed plugins, which `hostCopy` is read from.
    static let pluginsHubPath = "/api/dashboard/plugins/hub"

    /// This plugin in Hermes' plugin list, under its manifest name or the
    /// folder it was cloned into. Nil when the answer has no list.
    static func hostCopy(inPluginsHub response: [String: Any]) -> HostCopy? {
        guard response["plugins"] is [Any] else { return nil }
        guard let row = AgentPluginRow.list(from: response).first(where: \.isConduitPlugin) else {
            return .missing
        }
        return isOlder(row.version, than: capabilitiesVersion) ? .old : .notServed
    }

    static func state(from error: Error) -> State {
        if case DashboardTicketBridgeError.http(let status, _) = error, status == 404 || status == 405 {
            return .predatesCapabilities
        }
        return .unknown
    }
}

/// What the update notice over the main screen offers while no update
/// runs (AppState.showsNotifierPluginUpdateNotice).
enum NotifierPluginNoticeOffer: Equatable {
    case none
    /// The plugin isn't on the host, as far as Conduit can tell.
    case install
    case update
    /// The new plugin is on the host and waits for Hermes to restart.
    case restart
}

extension NotifierPluginStatus {
    /// `finishSetupOffersPlugin`: the Finish setting up card is still
    /// pending, and its Conduit plugin row offers Install, Update or Finish
    /// Update itself. One call to action is enough (a new user saw the same
    /// offer in the notice and in the card right under it), and an Update
    /// for a plugin that isn't there misleads.
    func noticeOffer(finishSetupOffersPlugin: Bool) -> NotifierPluginNoticeOffer {
        switch state {
        case .unknown:
            return .none
        case .predatesCapabilities:
            // The host manages the plugin: nothing to install or update from here.
            guard !isManaged else { return .none }
            switch hostCopy {
            case .old: return asksToUpdate && !finishSetupOffersPlugin ? .update : .none
            // Nothing one tap fixes; Settings > Conduit plugin has the steps.
            case .notServed: return .none
            // Installing isn't updating: Never still points at a missing
            // plugin, which most of Conduit needs.
            case .missing, nil: return finishSetupOffersPlugin ? .none : .install
            }
        case .reported:
            if finishSetupOffersPlugin { return .none }
            if updateRecommended { return .update }
            if restartPending { return .restart }
            return .none
        }
    }
}

extension NotifierPluginStatus {
    /// What Settings and Finish setting up say for a managed plugin.
    /// One line for a state the plugin lists under `degraded`. A code a
    /// newer plugin added is still shown, by its code.
    static func degradedText(_ code: String) -> String {
        switch code {
        case "workstream-recovery":
            return AppLocalization.string("A workstream that a Hermes restart stops stays interrupted instead of picking up again, because the plugin couldn't find how this Hermes stops its turns.", table: .notifications)
        case "workspace-files":
            return AppLocalization.string("The Folder is closed: Hermes couldn't say which folder it keeps files in. Check the files settings on the host.", table: .notifications)
        default:
            return AppLocalization.string("The plugin reports a limit on this host that this version of Conduit doesn't know (\(code)).", table: .notifications)
        }
    }

    static func managedText(_ managedBy: String?) -> String {
        guard let managedBy, !managedBy.isEmpty else {
            return AppLocalization.string("This dashboard's host keeps the plugin up to date.", table: .notifications)
        }
        return AppLocalization.string("\(managedBy) keeps the plugin up to date.", table: .notifications)
    }
}

/// Screens that ask to update the plugin for a feature it lacks (a 404, a
/// missing capability) read who manages the active dashboard's plugin here,
/// most without AppState at hand. On a host that manages it, an update from
/// Conduit isn't possible, so they say who keeps it up to date instead.
enum PluginUpdateAsk {
    /// Nil on a host that doesn't manage the plugin; "" when it does without a name.
    private static let activeManagedBy = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// Set with AppState's `notifierPlugin`, for the active dashboard.
    static func setActive(managedBy: String?) {
        activeManagedBy.withLock { $0 = managedBy }
    }

    static var isManaged: Bool { activeManagedBy.withLock { $0 } != nil }

    /// Who keeps the active host's plugin up to date, as it said: nil when
    /// it doesn't manage the plugin, "" when it does without a name.
    static var managedBy: String? { activeManagedBy.withLock { $0 } }

    /// `ask`, which asks to update (or install) the plugin, unless the active
    /// host manages it: then that the host's plugin lacks it, and who keeps it
    /// up to date.
    static func text(_ ask: String) -> String {
        managedAsk ?? ask
    }

    /// What a host that manages the plugin says in place of the ask (the
    /// Watch's too, through WatchPhoneContext), or nil when it doesn't.
    static var managedAsk: String? {
        activeManagedBy.withLock({ $0 }).map { managedAsk(by: $0) }
    }

    /// What a host managed by `managedBy` says in place of the ask.
    static func managedAsk(by managedBy: String) -> String {
        AppLocalization.string("The Conduit plugin on this host doesn't have this yet.", table: .notifications)
            + " " + NotifierPluginStatus.managedText(managedBy)
    }

    /// A reason shared with the Watch (Shared/, which can't see this) that
    /// asks to install or update the plugin, reworded on a host that manages it.
    static func reason(_ reason: String?) -> String? {
        guard let reason else { return nil }
        return [AppLocalization.string("Install or update the Hermes notifier plugin on your Hermes server."),
                LocalLiveProtocol.pluginMissingReason].contains(reason)
            ? text(reason) : reason
    }

    /// `ask` followed by `outcome`, which says what became of the user's
    /// action and stays on a host that manages the plugin too.
    static func text(_ ask: String, then outcome: String) -> String {
        text(ask, then: outcome, managedBy: managedBy)
    }

    /// The same for a host managed by `managedBy` (nil: it isn't).
    static func text(_ ask: String, then outcome: String, managedBy: String?) -> String {
        managedBy.map { managedAsk(by: $0) + " " + outcome } ?? ask
    }

    /// `ask`, or on a host that manages the plugin `lead` (what the ask
    /// also said: that sharing is paused, why a call was refused, the
    /// version a feature needs) followed by the managed text.
    static func text(_ ask: String, lead: String) -> String {
        text(ask, lead: lead, managedBy: managedBy)
    }

    /// `ask`, or on a host that manages the plugin `instead` (what went
    /// wrong when the plugin has the feature, such as an answer that
    /// couldn't be read) followed by who keeps the plugin up to date.
    static func text(_ ask: String, instead: String) -> String {
        managedBy.map { instead + " " + NotifierPluginStatus.managedText($0) } ?? ask
    }

    /// `text(_:lead:)` for a host other than the active one (a sharing
    /// destination that isn't the active dashboard), managed by `managedBy`.
    static func text(_ ask: String, lead: String, managedBy: String?) -> String {
        managedBy.map { lead + " " + managedAsk(by: $0) } ?? ask
    }

    /// A short title asking for the update, or "Not on this host" on a host that manages it.
    static func title(_ ask: String) -> String {
        isManaged ? AppLocalization.string("Not on this host") : ask
    }
}
