import ActivityKit
import Foundation

/// A running Hermes turn on the Lock Screen and in the Dynamic Island
/// (#605). Conduit starts one when it sends a turn and updates it from the
/// chat's stream while it runs; once Conduit is in the background the
/// notifier plugin keeps it current through the relay
/// (hermes-conduit-notifier `live_activity.py`, relay `live-activities.mjs`).
///
/// The attributes stay on the phone (the chat's title never reaches the
/// relay). `ContentState` is what pushes carry: its JSON keys are the
/// relay's `content-state` keys, so keep them in step.
///
/// A card for a turn sent from the user's computer is started by the relay
/// (#3605): its attributes come from the start push, so the title is blank
/// and the chat's title, the bot's name, its profile and its dashboard are
/// in `sealed`, which only this iPhone's pairing key opens (`card`). Their
/// JSON keys are the relay's `attributes` keys (`liveActivityStartPush`).
struct HermesTurnAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// A `HermesTurnPhase` raw value; unknown values read as thinking.
        var phase: String
        /// A `HermesToolCategory` raw value while a tool runs.
        var tool: String?
        /// Tools started this turn.
        var tools: Int
        /// How full the context is, in percent.
        var context: Int?
        /// When the turn ended, in seconds since 1970 (pushes can't carry a
        /// `Date` in a form ActivityKit's decoder reads).
        var endedAt: Double?

        init(phase: HermesTurnPhase, tool: HermesToolCategory? = nil, tools: Int = 0, context: Int? = nil, endedAt: Date? = nil) {
            self.phase = phase.rawValue
            self.tool = tool?.rawValue
            self.tools = tools
            self.context = context
            self.endedAt = endedAt?.timeIntervalSince1970
        }

        var turnPhase: HermesTurnPhase { HermesTurnPhase(rawValue: phase) ?? .thinking }
        var toolCategory: HermesToolCategory? { tool.flatMap(HermesToolCategory.init(rawValue:)) }
        var endDate: Date? { endedAt.map(Date.init(timeIntervalSince1970:)) }
    }

    /// The chat's title when the turn started.
    var chatTitle: String
    var startedAt: Date
    /// Conduit's UI language (`AppLanguageStore`), so the activity speaks
    /// the same language as the app.
    var language: String
    /// Opens the chat (`conduit://session/<id>?profile=<name>&dashboard=<uuid>`).
    var link: URL
    /// Every id the chat is known under (runtime, stored, lineage), so the
    /// app can tell which chat's events update it after a relaunch.
    var sessionIDs: [String]
    /// The profile's name and its backdrop glow color (`#rrggbb`), so the
    /// card is lit like the app. Optional: activities started by an older
    /// build decode without them.
    var profileName: String? = nil
    var glowHex: String? = nil
    /// The saved dashboard the turn ran on (`SavedDashboard.id`), so a
    /// relaunched Conduit settles it only against that dashboard's live
    /// sessions. Optional: activities started by an older build have none.
    var dashboardID: String? = nil
    /// The plugin's sealed card details, on a card the relay started for a
    /// turn sent from the user's computer (#3605); nil on one Conduit
    /// started.
    var sealed: HermesTurnSealed? = nil

    enum CodingKeys: String, CodingKey {
        case chatTitle, startedAt, language, link, sessionIDs, profileName, glowHex, dashboardID, sealed
    }

    /// What the card shows and where a tap goes: the attributes Conduit
    /// set, or for a card the relay started, what its sealed details say.
    var card: HermesTurnCard { HermesTurnCard(self) }

    /// The glow color (`#rrggbb` only, as `ProfileGlowRGB.hex` writes it),
    /// nil when there is none or it doesn't parse.
    var glowColor: (red: Double, green: Double, blue: Double)? {
        Self.rgb(glowHex)
    }

    static func rgb(_ value: String?) -> (red: Double, green: Double, blue: Double)? {
        guard var hex = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        return (Double((value >> 16) & 0xff) / 255, Double((value >> 8) & 0xff) / 255, Double(value & 0xff) / 255)
    }
}

extension HermesTurnAttributes {
    /// Reads Conduit's own attributes and a start push's alike. A push
    /// can't carry a `Date` in a form every decoder takes, so `startedAt`
    /// is read as seconds, since 1970 (the relay's) or since 2001 (Foundation's
    /// own), whichever the size says; a title or language a push leaves out
    /// reads as blank, and sealed details that don't read as none.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        chatTitle = try container.decodeIfPresent(String.self, forKey: .chatTitle) ?? ""
        if let seconds = try? container.decode(Double.self, forKey: .startedAt) {
            startedAt = Self.date(seconds: seconds)
        } else {
            startedAt = try container.decode(Date.self, forKey: .startedAt)
        }
        language = try container.decodeIfPresent(String.self, forKey: .language) ?? ""
        if let text = try? container.decode(String.self, forKey: .link), let url = URL(string: text) {
            link = url
        } else {
            link = try container.decode(URL.self, forKey: .link)
        }
        sessionIDs = try container.decodeIfPresent([String].self, forKey: .sessionIDs) ?? []
        profileName = try container.decodeIfPresent(String.self, forKey: .profileName)
        glowHex = try container.decodeIfPresent(String.self, forKey: .glowHex)
        dashboardID = try container.decodeIfPresent(String.self, forKey: .dashboardID)
        sealed = (try? container.decodeIfPresent(HermesTurnSealed.self, forKey: .sealed)) ?? nil
    }

    /// A time given in seconds: past this many it is since 1970 (2017 on),
    /// else since 2001 (until 2048).
    static func date(seconds: Double) -> Date {
        seconds >= 1_500_000_000 ? Date(timeIntervalSince1970: seconds) : Date(timeIntervalSinceReferenceDate: seconds)
    }
}

/// The plugin's sealed envelope as a start push carries it: the fields of
/// hermes-conduit-notifier's `e2e.seal_live_activity`, which
/// `NotificationE2E.openSealed` checks.
struct HermesTurnSealed: Codable, Hashable {
    var v: Int
    var kid: String
    var msg: String
    var iat: Int
    var tok: String
    var z: Int
    var req: String
    var n: String
    var ct: String

    var object: [String: Any] {
        ["v": v, "kid": kid, "msg": msg, "iat": iat, "tok": tok, "z": z, "req": req, "n": n, "ct": ct]
    }
}

/// What a card shows and where its tap goes. For a card Conduit started,
/// its own attributes; for one the relay started (#3605), its sealed
/// details, opened with this iPhone's pairing key: the chat's title, the
/// bot's name, its profile (whose glow this iPhone keeps, `HermesTurnGlows`)
/// and the dashboard that key belongs to. Sealed details no key opens leave
/// the card untitled, with the link's session id alone.
struct HermesTurnCard: Equatable {
    let title: String
    let profileName: String?
    let profile: String?
    let dashboardID: String?
    let glowHex: String?
    let link: URL

    init(_ attributes: HermesTurnAttributes, opened: HermesTurnSealedCard?? = .none) {
        let sealed: HermesTurnSealedCard? = {
            if case .some(let given) = opened { return given }
            guard let envelope = attributes.sealed else { return nil }
            return HermesTurnSealedCard.cached(envelope, sessionIDs: attributes.sessionIDs)
        }()
        guard attributes.sealed != nil else {
            title = attributes.chatTitle
            profileName = attributes.profileName
            if case .session(_, let profile, _)? = HermesTurnLink(url: attributes.link) { self.profile = profile } else { profile = nil }
            dashboardID = attributes.dashboardID
            glowHex = attributes.glowHex
            link = attributes.link
            return
        }
        title = sealed?.title ?? ""
        profileName = sealed?.profileName
        profile = sealed?.profile
        dashboardID = sealed?.dashboardID
        glowHex = sealed.flatMap { HermesTurnGlows.hex(dashboardID: $0.dashboardID, profile: $0.profile) }
        let id = sealed?.sessionID ?? attributes.sessionIDs.first
        link = id.map { HermesTurnLink.session(id: $0, profile: sealed?.profile, dashboard: sealed?.dashboardID).url } ?? attributes.link
    }

    /// The glow color (`#rrggbb` only, as `ProfileGlowRGB.hex` writes it),
    /// nil when there is none or it doesn't parse.
    var glowColor: (red: Double, green: Double, blue: Double)? {
        HermesTurnAttributes.rgb(glowHex)
    }
}

/// The card's tap link, `conduit://session/<id>?profile=<name>&dashboard=<uuid>`,
/// as Conduit's ConduitAppLink writes and reads it (the widget extension
/// doesn't build that file).
enum HermesTurnLink: Equatable {
    case session(id: String, profile: String?, dashboard: String?)

    init?(url: URL) {
        guard url.scheme?.lowercased() == "conduit", url.host?.lowercased() == "session",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let id = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !id.isEmpty, !id.contains("/") else { return nil }
        func item(_ name: String) -> String? {
            let value = components.queryItems?.first { $0.name == name }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        self = .session(id: id, profile: item("profile"), dashboard: item("dashboard"))
    }

    var url: URL {
        switch self {
        case .session(let id, let profile, let dashboard):
            var components = URLComponents()
            components.scheme = "conduit"
            components.host = "session"
            components.path = "/" + id
            let items = [
                profile.map { URLQueryItem(name: "profile", value: $0) },
                dashboard.map { URLQueryItem(name: "dashboard", value: $0) },
            ].compactMap { $0 }
            if !items.isEmpty { components.queryItems = items }
            return components.url ?? URL(string: "conduit://session")!
        }
    }
}

enum HermesTurnPhase: String, Codable, CaseIterable {
    case thinking
    case writing
    case tool
    case approval
    case input
    case done
    case failed
    case stopped

    var isFinished: Bool { self == .done || self == .failed || self == .stopped }
    var waitsOnUser: Bool { self == .approval || self == .input }
}

/// What kind of tool is running. Same list as the plugin's
/// `live_activity.tool_category`: never a tool's own name.
enum HermesToolCategory: String, Codable, CaseIterable {
    case tool, terminal, code, files, web, browser, agents, memory, images, audio
    case planning, schedule, messages, skills, connector, phone, home

    private static let exact: [String: HermesToolCategory] = [
        "terminal": .terminal, "process": .terminal, "process_manage": .terminal, "execute_code": .code,
        "read_file": .files, "write_file": .files, "patch": .files, "search_files": .files,
        "web_search": .web, "web_extract": .web, "web_crawl": .web,
        "delegate_task": .agents, "memory": .memory, "session_search": .memory,
        "vision_analyze": .images, "image_generate": .images, "text_to_speech": .audio,
        // The names newer Hermes gives `todo`, `cronjob` and (above) `process`.
        "todo_list": .planning, "cronjob_manage": .schedule,
        "todo": .planning, "cronjob": .schedule, "send_message": .messages, "message_agent": .messages,
        "skill_view": .skills, "skill_manage": .skills, "skills_list": .skills,
        // The user's computer, not the iPhone (Control from Hermes), as the plugin says.
        "conduit_user_computer": .tool,
    ]
    private static let prefixes: [(String, HermesToolCategory)] = [
        ("browser_", .browser), ("mcp_", .connector), ("conduit_", .phone),
        ("ha_", .home), ("web_", .web), ("skill", .skills),
    ]

    init(toolName: String) {
        let name = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let category = Self.exact[name] {
            self = category
        } else if let match = Self.prefixes.first(where: { name.hasPrefix($0.0) }) {
            self = match.1
        } else {
            self = .tool
        }
    }
}

/// The words the activity shows, in the app's language. Every key here is
/// in Conduit/Localizable.xcstrings (the widget extension bundles it).
enum HermesTurnCopy {
    static func status(_ state: HermesTurnAttributes.ContentState, language: String) -> String {
        WidgetLocalization.string(statusKey(state), language: language)
    }

    static func statusKey(_ state: HermesTurnAttributes.ContentState) -> String {
        switch state.turnPhase {
        case .thinking: "Thinking"
        case .writing: "Writing"
        case .approval: "Waiting for your approval"
        case .input: "Waiting for your answer"
        case .done: "Finished"
        case .failed: "Turn failed"
        case .stopped: "Stopped"
        case .tool: toolKey(state.toolCategory ?? .tool)
        }
    }

    static func toolKey(_ category: HermesToolCategory) -> String {
        switch category {
        case .tool: "Using a tool"
        case .terminal: "Running a command"
        case .code: "Running code"
        case .files: "Working with files"
        case .web: "Searching the web"
        case .browser: "Using the browser"
        case .agents: "Working with subagents"
        case .memory: "Checking memory"
        case .images: "Working with images"
        case .audio: "Making audio"
        case .planning: "Planning"
        case .schedule: "Scheduling"
        case .messages: "Sending a message"
        case .skills: "Using a skill"
        case .connector: "Using a connector"
        case .phone: "Using your iPhone"
        case .home: "Using your smart home"
        }
    }

    /// Interpolated like AppLocalization, so the catalog's plural
    /// variants ("1 tool", Russian one/few/many) are picked.
    static func tools(_ count: Int, language: String) -> String {
        String(localized: "\(count) tools", bundle: WidgetLocalization.bundle(language: language), locale: locale(language))
    }

    static func context(_ percent: Int, language: String) -> String {
        // Pushed states skip the app's own clamp.
        let clamped = max(0, min(100, percent))
        let value = (Double(clamped) / 100).formatted(.percent.precision(.fractionLength(0)).locale(locale(language)))
        return String(localized: "Context \(value)", bundle: WidgetLocalization.bundle(language: language), locale: locale(language))
    }

    /// The widgets' rule (WidgetLocalization.locale): the language the
    /// words resolved to, so a device language Conduit doesn't ship, or a
    /// pinned one no longer shipped, keeps numbers beside its words.
    static func locale(_ language: String) -> Locale {
        WidgetLocalization.locale(language: language)
    }
}
