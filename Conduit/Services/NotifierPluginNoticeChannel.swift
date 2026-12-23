import Foundation

/// Which plugin versions the update notice asks for, and which ones a
/// dashboard's Hermes installs (Settings > Conduit plugin > Update notices).
/// Everyone is on the stable version unless they choose otherwise: asking
/// after each plugin merge between Conduit releases nags, and Hermes' nightly
/// plugin update restarts for each one. Testers who want every release pick
/// Every new version. A dashboard with plugin 0.340+ keeps the choice itself
/// (`NotifierPluginHostChannel`), so its nightly update follows it too.
enum NotifierPluginNoticeChannel: String, CaseIterable, Identifiable {
    /// Every plugin version on main.
    case everyVersion
    /// Only the stable version: the plugin this build was archived with,
    /// or channels.yaml's `stable:` when that is newer.
    case stableOnly
    /// No notice for any version or missing feature: updates wait in
    /// Settings > Conduit plugin. An update already on the host still asks
    /// for its restart.
    case never

    static let key = "conduit.notifierPlugin.noticeChannel"
    /// The saved dashboards that haven't been told the last choice made here.
    static let untoldKey = "conduit.notifierPlugin.noticeChannelUntold"

    var id: String { rawValue }

    /// Stable versions only when nothing is saved, and for the Automatic
    /// choice this replaced, which asked TestFlight builds for every version
    /// (2026-10-30, too many plugin updates).
    static func load(from defaults: UserDefaults) -> NotifierPluginNoticeChannel {
        defaults.string(forKey: key).flatMap(NotifierPluginNoticeChannel.init(rawValue:)) ?? .stableOnly
    }

    /// Whether the notice asks for every version on main.
    var followsMain: Bool { self == .everyVersion }

    /// Whether the notice, the Settings card and Finish setting up ask for
    /// an update at all.
    var asksToUpdate: Bool { self != .never }
}

/// Which plugin versions a dashboard's Hermes installs, as its plugin
/// reports it (`update_channel`, plugin 0.340+). On stable its Hermes stays
/// on that version, its own nightly update included, until a Conduit names a
/// newer one. A host that Hermes updates another way reports none.
enum NotifierPluginHostChannel: Equatable {
    /// No Conduit has told it yet: it installs every version.
    case unset
    case stable(version: String)
    case latest

    static let path = "/api/plugins/conduit_push/self/channel"

    /// Nil when the plugin doesn't say.
    init?(from response: [String: Any]) {
        guard response["ok"] as? Bool == true, let report = response["update_channel"] as? [String: Any] else { return nil }
        switch report["channel"] as? String {
        case nil: self = .unset
        case "latest": self = .latest
        case "stable":
            guard let version = report["version"] as? String else { return nil }
            self = .stable(version: version)
        default: return nil
        }
    }

    /// What the host's plugin takes at `path`.
    var body: [String: Any]? {
        switch self {
        case .unset: return nil
        case .stable(let version): return ["channel": "stable", "version": version]
        case .latest: return ["channel": "latest"]
        }
    }

    /// What to tell a host that reports `self`, or nil when it already does
    /// what it should. A choice made here since it was last told (`untold`)
    /// goes to it; otherwise one that has its own keeps it, so another
    /// device's choice stands, except that a newer Conduit moves its stable
    /// version forward. `stable` is nil on a build that names none.
    func change(to choice: NotifierPluginNoticeChannel, untold: Bool, stable: String?) -> NotifierPluginHostChannel? {
        if choice.followsMain, self == .unset || untold { return self == .latest ? nil : .latest }
        guard let stable else { return nil }
        switch self {
        case .stable(let version): return NotifierPluginStatus.isOlder(version, than: stable) ? .stable(version: stable) : nil
        case .unset: return .stable(version: stable)
        case .latest: return untold ? .stable(version: stable) : nil
        }
    }
}
