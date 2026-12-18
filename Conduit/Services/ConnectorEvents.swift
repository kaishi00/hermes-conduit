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
    /// A webhook rule's filters: the routes it comes through (an MCP event
    /// subscription is one) and the event types, or type.action.
    var routes: [String] = []
    var events: [String] = []

    /// Read as Save stores the source (trimmed, lowercased), so a platform
    /// typed under Other as "Webhook" shows the fields it will save.
    var isWebhook: Bool { source.trimmingCharacters(in: .whitespaces).lowercased() == ConnectorEventSource.webhook }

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
        routes = Self.strings(json["routes"])
        events = Self.strings(json["events"])
    }

    private static func strings(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { $0 as? String }
    }

    /// The plugin's field names, for a save: every field the editor shows.
    /// A webhook rule's own filters go only with a webhook rule, so a plugin
    /// from before them (which refuses a field it doesn't know) still saves
    /// every other rule.
    var fields: [String: Any] {
        var fields: [String: Any] = [
            "name": name, "source": source, "enabled": enabled, "delivery": delivery.rawValue,
            "content": content.rawValue, "bot_chat_only": botChatOnly, "words": words,
        ]
        if isWebhook {
            fields["routes"] = routes
            fields["events"] = events
        } else {
            fields["senders"] = senders
            fields["chats"] = chats
        }
        return fields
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
    /// The platforms the editor lists; Other types any other a gateway serves.
    var sources: [String]
    /// The webhook routes and MCP event subscriptions a webhook rule can name.
    var webhookRoutes: [ConnectorWebhookRoute]
    /// Whether this plugin can test a rule on a made-up sample (Test Rule).
    var supportsPreview: Bool

    init?(response: [String: Any]) {
        guard let rules = response["rules"] as? [[String: Any]] else { return nil }
        supported = response["supported"] as? Bool ?? false
        self.rules = rules.compactMap(ConnectorEventRule.init(json:))
        log = (response["log"] as? [[String: Any]] ?? []).enumerated()
            .compactMap { ConnectorEventLogEntry(json: $0.element, index: $0.offset) }
        let offered = (response["sources"] as? [Any] ?? []).compactMap { $0 as? String }
        sources = offered.isEmpty ? ConnectorEventSource.offered : offered
        webhookRoutes = (response["webhook_routes"] as? [[String: Any]] ?? []).compactMap(ConnectorWebhookRoute.init(json:))
        supportsPreview = response["supports_preview"] as? Bool ?? false
    }
}

/// A made-up event to test a rule on (Test Rule). Only what that platform's
/// events carry is sent: a webhook's route, event type and action, or
/// another platform's sender and place. The plugin refuses a field of the
/// other shape, so a route alone can't match an empty email.
struct ConnectorEventSample: Equatable {
    var sender = ""
    var place = ""
    var route = ""
    var eventType = ""
    var action = ""
    var headline = ""
    var text = ""

    func fields(isWebhook: Bool) -> [String: String] {
        var fields = ["headline": headline, "text": text]
        if isWebhook {
            fields["route"] = route
            fields["event_type"] = eventType
            fields["action"] = action
        } else {
            fields["sender"] = sender
            fields["place"] = place
        }
        // Trimmed as the rule's own typed lists are, a blank field left out.
        return fields.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
    }
}

/// What testing a rule on a sample answers (`POST /event-routes/preview`):
/// matching and order only, never delivery.
enum ConnectorEventPreviewOutcome: String, Equatable {
    case match
    case noMatch = "no_match"
    /// An earlier rule matches the sample first, so this one never would.
    case shadowed
    case off
}

/// A webhook route the bot's deliveries come through, as the plugin lists
/// it (webhook_routes.describe): one that starts an agent run, for this
/// bot's profile. An MCP event subscription is one too, named by its server
/// and event.
struct ConnectorWebhookRoute: Identifiable, Equatable {
    let name: String
    let isMCP: Bool
    let server: String
    let event: String
    let description: String
    /// The event types the route takes (its own filter), when it has one.
    let events: [String]

    var id: String { name }

    /// The editor's rows: the host's routes, then the rule's routes the host
    /// no longer lists (so they can be taken off), one row per name by the
    /// comparison the toggles use, so no two rows share one toggle.
    static func rows(listed: [ConnectorWebhookRoute], ruleRoutes: [String]) -> [ConnectorWebhookRoute] {
        var kept: [ConnectorWebhookRoute] = []
        for route in listed + ruleRoutes.map({ ConnectorWebhookRoute(name: $0) })
        where !kept.contains(where: { $0.name.caseInsensitiveCompare(route.name) == .orderedSame }) {
            kept.append(route)
        }
        return kept
    }

    init(name: String, isMCP: Bool = false, server: String = "", event: String = "", description: String = "",
         events: [String] = []) {
        self.name = name
        self.isMCP = isMCP
        self.server = server
        self.event = event
        self.description = description
        self.events = events
    }

    init?(json: [String: Any]) {
        guard let name = json["name"] as? String, !name.isEmpty else { return nil }
        let server = json["server"] as? String ?? ""
        let event = json["event"] as? String ?? ""
        self.init(name: name, isMCP: json["kind"] as? String == "mcp" && !server.isEmpty && !event.isEmpty,
                  server: server, event: event, description: json["description"] as? String ?? "",
                  events: (json["events"] as? [Any] ?? []).compactMap { $0 as? String })
    }

    /// "linear", or an MCP subscription as "tracker: ticket.created".
    var title: String { isMCP ? "\(server): \(event)" : name }

    var subtitle: String {
        if isMCP { return AppLocalization.string("MCP event", table: .bots) }
        if !description.isEmpty { return description }
        return events.joined(separator: ", ")
    }
}

enum ConnectorEventSource {
    /// A webhook route's deliveries, MCP event subscriptions' included.
    static let webhook = "webhook"
    static let offered = ["email", "slack", "telegram", "discord", "whatsapp", "signal", "sms", "matrix",
                          "mattermost", "teams", webhook]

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
        case "webhook": return "Webhook"
        default:
            return platform.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    static func symbol(_ platformName: String) -> String {
        switch platformName.lowercased() {
        case "email": return "envelope"
        case "sms", "imessage": return "message"
        case "slack", "discord", "mattermost", "teams", "matrix", "irc": return "number"
        case "webhook", "mcp": return "bolt.horizontal"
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

    /// Tests the unsaved rule on a made-up sample, in the saved rules' order
    /// (a saved rule keeps its place; a new one comes after them all). No
    /// event is sent, nothing is saved, no turn starts.
    @MainActor
    func preview(_ rule: ConnectorEventRule, sample: ConnectorEventSample) async throws -> ConnectorEventPreviewOutcome {
        var body: [String: Any] = ["rule": rule.fields, "sample": sample.fields(isWebhook: rule.isWebhook)]
        if !rule.id.isEmpty { body["rule_id"] = rule.id }
        let answer = try await request(route("/preview"), "POST", body)
        guard let outcome = (answer["outcome"] as? String).flatMap(ConnectorEventPreviewOutcome.init(rawValue:)) else {
            throw BotWorkstreamsClient.Failure.malformed
        }
        return outcome
    }
}

/// An event a rule brought to the Bot Chat, as the plugin writes it
/// (event_routes.NOTICE_HEADER and WAKE_HEADER, then From, In, Event,
/// Subject or Headline, Link, then the sender's words fenced as data). A notice is a note in
/// the chat; a woken one is the turn's trigger, with the bot's reply below.
struct ConnectorEvent: Equatable {
    let rule: String
    let source: String
    /// Woke the Bot Chat for a turn: the reply follows.
    let woke: Bool
    var from = ""
    var place = ""
    /// A webhook's event type and action ("Issue.create").
    var kind = ""
    var headline = ""
    /// A webhook's link (its issue or pull request), http or https only.
    var link: URL?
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
            } else if line.hasPrefix("Event: ") {
                event.kind = String(line.dropFirst(7))
            } else if line.hasPrefix("Link: ") {
                event.link = Self.webLink(String(line.dropFirst(6)))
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

    /// Who sent it and where (or which event), on one line.
    var byline: String {
        [from, place, kind].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The link the plugin wrote, only as a web page: outside content never
    /// opens an app or a file.
    static func webLink(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}
