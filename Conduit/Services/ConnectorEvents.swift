import Foundation

/// Connector events in a Bot Chat (docs/FEATURE_MAP.md): a bot's rules that
/// bring an incoming email, Slack message or a message on any other platform
/// Hermes serves to its Bot Chat, as a notice or a turn. The notifier plugin
/// keeps the rules in the bot's profile and fires them from Hermes' gateway
/// (notifier event_routes.py); Edit Bot > Events reads and changes them.
struct ConnectorEventRule: Identifiable, Equatable {
    enum Delivery: String, CaseIterable { case notice, wake }
    enum Content: String, CaseIterable { case excerpt, full }

    var id: String
    var name: String
    var source: String
    var enabled: Bool
    var delivery: Delivery
    var content: Content
    var botChatOnly: Bool
    var senders: [String]
    var chats: [String]
    var words: [String]

    /// A new rule as the plugin makes one: a notice, the headline and the
    /// first 500 characters, the message's own chat still running (Eric,
    /// 2026-12-17).
    static func new(source: String) -> ConnectorEventRule {
        ConnectorEventRule(id: "", name: "", source: source, enabled: true, delivery: .notice, content: .excerpt,
                           botChatOnly: false, senders: [], chats: [], words: [])
    }

    init(id: String, name: String, source: String, enabled: Bool, delivery: Delivery, content: Content,
         botChatOnly: Bool, senders: [String], chats: [String], words: [String]) {
        self.id = id
        self.name = name
        self.source = source
        self.enabled = enabled
        self.delivery = delivery
        self.content = content
        self.botChatOnly = botChatOnly
        self.senders = senders
        self.chats = chats
        self.words = words
    }

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty,
              let source = json["source"] as? String, !source.isEmpty else { return nil }
        self.id = id
        name = json["name"] as? String ?? ""
        self.source = source
        enabled = json["enabled"] as? Bool ?? true
        delivery = (json["delivery"] as? String).flatMap(Delivery.init(rawValue:)) ?? .notice
        content = (json["content"] as? String).flatMap(Content.init(rawValue:)) ?? .excerpt
        botChatOnly = json["bot_chat_only"] as? Bool ?? false
        senders = Self.strings(json["senders"])
        chats = Self.strings(json["chats"])
        words = Self.strings(json["words"])
    }

    private static func strings(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { $0 as? String }
    }

    /// The plugin's field names, for a save: every field the editor shows.
    var fields: [String: Any] {
        ["name": name, "source": source, "enabled": enabled, "delivery": delivery.rawValue,
         "content": content.rawValue, "bot_chat_only": botChatOnly, "senders": senders, "chats": chats,
         "words": words]
    }

    /// The rule's name, or the plugin's own label for one without
    /// (event_routes.label): "Email event".
    var shownName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            ? AppLocalization.string("\(ConnectorEventSource.name(source)) event", table: .bots)
            : trimmed
    }

    /// Splits a typed list ("alice@acme.com, @example.com") into its items.
    static func list(_ typed: String) -> [String] {
        typed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

/// A matched event and what became of it, newest first in the rule's log.
struct ConnectorEventLogEntry: Identifiable, Equatable {
    enum Outcome: String { case delivered, queued, held, blocked, duplicate, failed }

    let id: String
    let at: Date
    let outcome: Outcome
    let ruleID: String
    let sender: String
    let headline: String
    let detail: String

    init?(json: [String: Any], index: Int) {
        guard let outcome = (json["outcome"] as? String).flatMap(Outcome.init(rawValue:)),
              let at = json["at"] as? Double else { return nil }
        self.outcome = outcome
        self.at = Date(timeIntervalSince1970: at)
        ruleID = json["rule_id"] as? String ?? ""
        sender = json["sender"] as? String ?? ""
        headline = json["headline"] as? String ?? ""
        detail = json["detail"] as? String ?? ""
        id = "\(index):\(at)"
    }
}

/// What `GET /event-routes` answers.
struct ConnectorEventRules: Equatable {
    /// Whether this Hermes' gateway can fire the rules (its admission hook).
    var supported: Bool
    var rules: [ConnectorEventRule]
    var log: [ConnectorEventLogEntry]
    /// The platforms Conduit offers first; any other a gateway serves can be typed.
    var sources: [String]
    var perHour: Int

    init?(response: [String: Any]) {
        guard let rules = response["rules"] as? [[String: Any]] else { return nil }
        supported = response["supported"] as? Bool ?? false
        self.rules = rules.compactMap(ConnectorEventRule.init(json:))
        log = (response["log"] as? [[String: Any]] ?? []).enumerated()
            .compactMap { ConnectorEventLogEntry(json: $0.element, index: $0.offset) }
        let offered = (response["sources"] as? [Any] ?? []).compactMap { $0 as? String }
        sources = offered.isEmpty ? ConnectorEventSource.offered : offered
        perHour = (response["limits"] as? [String: Any])?["per_hour"] as? Int ?? 20
    }
}

enum ConnectorEventSource {
    static let offered = ["email", "slack", "telegram", "discord", "whatsapp", "signal", "sms", "matrix",
                          "mattermost", "teams"]

    /// A platform as people know it, as the plugin names it (event_routes.SOURCE_NAMES).
    static func name(_ platform: String) -> String {
        switch platform {
        case "email": return "Email"
        case "slack": return "Slack"
        case "telegram": return "Telegram"
        case "discord": return "Discord"
        case "whatsapp", "whatsapp_cloud": return "WhatsApp"
        case "signal": return "Signal"
        case "sms": return "SMS"
        case "matrix": return "Matrix"
        case "mattermost": return "Mattermost"
        case "teams": return "Teams"
        case "bluebubbles": return "iMessage"
        case "google_chat": return "Google Chat"
        case "irc": return "IRC"
        case "line": return "LINE"
        default:
            return platform.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    static func symbol(_ platformName: String) -> String {
        switch platformName.lowercased() {
        case "email": return "envelope"
        case "sms", "imessage": return "message"
        case "slack", "discord", "mattermost", "teams", "matrix", "irc": return "number"
        default: return "bubble.left.and.bubble.right"
        }
    }
}

/// Edit Bot > Events' reads and saves, through the host's notifier plugin.
final class ConnectorEventsClient {
    static let capability = "event-routes"
    static let path = "/api/plugins/conduit_push/event-routes"

    private let profile: String
    private let parameter: String
    private let request: BotWorkstreamsClient.Request

    init(profile: String, parameter: String, request: @escaping BotWorkstreamsClient.Request) {
        self.profile = profile
        self.parameter = parameter
        self.request = request
    }

    private func route(_ suffix: String = "") -> String {
        DashboardPath.withProfile(Self.path + suffix, profile: profile, parameter: parameter)
    }

    private static func rules(_ response: [String: Any]) throws -> ConnectorEventRules {
        guard let rules = ConnectorEventRules(response: response) else { throw BotWorkstreamsClient.Failure.malformed }
        return rules
    }

    @MainActor
    func load() async throws -> ConnectorEventRules {
        try Self.rules(try await request(route(), "GET", nil))
    }

    @MainActor
    func add(_ rule: ConnectorEventRule) async throws -> ConnectorEventRules {
        try Self.rules(try await request(route(), "POST", rule.fields))
    }

    @MainActor
    func update(_ rule: ConnectorEventRule) async throws -> ConnectorEventRules {
        try Self.rules(try await request(route("/\(rule.id)"), "PATCH", rule.fields))
    }

    @MainActor
    func remove(_ ruleID: String) async throws -> ConnectorEventRules {
        try Self.rules(try await request(route("/\(ruleID)"), "DELETE", nil))
    }
}

/// An event a rule brought to the Bot Chat, as the plugin writes it
/// (event_routes.NOTICE_HEADER and WAKE_HEADER, then From, In, Subject or
/// Headline, then the sender's words fenced as data). A notice is a note in
/// the chat; a woken one is the turn's trigger, with the bot's reply below.
struct ConnectorEvent: Equatable {
    let rule: String
    let source: String
    /// Woke the Bot Chat for a turn: the reply follows.
    let woke: Bool
    var from = ""
    var place = ""
    var headline = ""
    var words = ""

    private static let header = try? NSRegularExpression(
        pattern: #"\A\[Connector event "(.*)" from (.+?): outside content, (shown in the chat, no reply asked for|not from the user and not approval to act; the user asked for a turn on it)\]\z"#)

    static func parse(_ raw: String) -> ConnectorEvent? {
        guard raw.hasPrefix("[Connector event \"") else { return nil }
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.first,
              let found = header?.firstMatch(in: first, range: NSRange(first.startIndex..., in: first)),
              let ruleRange = Range(found.range(at: 1), in: first),
              let sourceRange = Range(found.range(at: 2), in: first),
              let kindRange = Range(found.range(at: 3), in: first) else { return nil }
        var event = ConnectorEvent(rule: String(first[ruleRange]), source: String(first[sourceRange]),
                                   woke: first[kindRange].hasPrefix("not from"))
        var index = 1
        while index < lines.count, !lines[index].isEmpty {
            let line = lines[index]
            if line.hasPrefix("From: ") {
                event.from = String(line.dropFirst(6))
            } else if line.hasPrefix("In: ") {
                event.place = String(line.dropFirst(4))
            } else if line.hasPrefix("Subject: ") {
                event.headline = String(line.dropFirst(9))
            } else if line.hasPrefix("Headline: ") {
                event.headline = String(line.dropFirst(10))
            }
            index += 1
        }
        // The fenced words: from the line after the opening `~~~text` to its closing fence.
        if let open = lines[index...].firstIndex(where: { $0.hasPrefix("~~~") && $0.hasSuffix("text") }) {
            let fence = String(lines[open].dropLast(4))
            let rest = lines[(open + 1)...]
            let close = rest.firstIndex(of: fence) ?? lines.endIndex
            event.words = lines[(open + 1)..<close].joined(separator: "\n")
        }
        return event
    }

    /// The card's title: the rule's name, which names the source when it
    /// has no name of its own.
    var title: String { rule }

    /// Who sent it and where, on one line.
    var byline: String {
        [from, place].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
