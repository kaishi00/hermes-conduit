//
//  RichComposedCard.swift
//  Conduit
//
//  A card Hermes builds itself (issue 1946): sections of elements (text,
//  metrics, badges, icons, pictures, progress bars, dividers, fields and
//  buttons), and the buttons any card can carry at its foot. Conduit owns
//  the look: Hermes picks roles and tones, never fonts or colors. A button
//  opens a link, copies, sends a message as the user, or taps: the tap
//  reaches Hermes through the plugin's /boards/taps route, then the user's
//  message about it goes, and Hermes hears the card as the user saw it and
//  the fields as they left them. A tap is the user's OK for exactly what
//  the card showed (Eric, 2026-11-07).
//

import SwiftUI

/// A tone Hermes picks for an element; Conduit picks its color.
enum RichTone: String, Hashable {
    case neutral, accent, good, warning, bad

    init(json value: Any?) {
        self = (value as? String).flatMap(RichTone.init(rawValue:)) ?? .neutral
    }
}

struct RichButton: Equatable, Hashable {
    enum Action: String { case open, copy, send, tap, run }
    enum Style: String { case primary, plain, destructive }

    let label: String
    let action: Action
    /// tap: what Hermes hears was tapped.
    let id: String?
    /// open: the link; copy: the text; send: the message.
    let target: String?
    let symbol: String?
    let style: Style
    /// Asked before it goes.
    let confirm: String?
    /// run: the function in the card's code it calls.
    let on: String?
    /// Its place in the card's actions (or its section's items), as the
    /// card's code names it, however many before it couldn't be drawn.
    let place: Int

    init?(json: [String: Any], place: Int = 0) {
        guard let label = json["label"] as? String,
              let action = (json["action"] as? String).flatMap(Action.init(rawValue:)) else { return nil }
        self.label = label
        self.action = action
        id = json["id"] as? String
        target = json["target"] as? String
        symbol = json["symbol"] as? String
        style = (json["style"] as? String).flatMap(Style.init(rawValue:)) ?? .plain
        confirm = json["confirm"] as? String
        on = json["on"] as? String
        self.place = place
        switch action {
        case .tap: guard id != nil else { return nil }
        case .open, .copy, .send: guard target != nil else { return nil }
        case .run: guard on != nil else { return nil }
        }
    }

    /// An open button's link, when it's one the card may open.
    var openURL: URL? {
        guard action == .open, let target, RichCardSchema.isOpenable(target) else { return nil }
        return URL(string: target)
    }
}

struct RichField: Equatable, Hashable {
    enum Input: String { case text, choice, toggle, date, number, slider, stepper, segmented }

    /// What the host keeps of a text field's value (the plugin's
    /// MAX_VALUE_CHARS), so a field holds no more.
    static let maxTextCharacters = 2000

    let id: String
    let input: Input
    let label: String?
    let value: String?
    let lines: Int
    let options: [String]
    let min: Double?
    let max: Double?
    /// slider and stepper: how far one move goes.
    let step: Double
    let placeholder: String?

    init?(json: [String: Any]) {
        guard let id = json["id"] as? String,
              let input = (json["input"] as? String).flatMap(Input.init(rawValue:)) else { return nil }
        self.id = id
        self.input = input
        label = json["label"] as? String
        value = json["value"] as? String
        lines = (json["lines"] as? Int) ?? 1
        options = json["options"] as? [String] ?? []
        min = (json["min"] as? NSNumber)?.doubleValue
        max = (json["max"] as? NSNumber)?.doubleValue
        step = (json["step"] as? NSNumber).map(\.doubleValue).flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? 1
        placeholder = json["placeholder"] as? String
    }

    /// A number as the card writes it (as JavaScript's String does for the
    /// numbers a card holds): whole ones with no point.
    /// Always plain digits, never an exponent, as the host's number shape
    /// (`^-?[0-9]+(\.[0-9]+)?$`) takes them.
    static func written(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if value == value.rounded() { return abs(value) < 1e15 ? String(Int64(value)) : String(format: "%.0f", value) }
        var text = String(format: "%.\(decimals(value))f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// How many decimals a number is written with, an exponent's (1e-07) counted.
    static func decimals(_ value: Double) -> Int {
        let text = String(value)
        let parts = text.split(separator: "e", maxSplits: 1)
        let fraction = parts.first.map { $0.split(separator: ".").dropFirst().first?.count ?? 0 } ?? 0
        let exponent = parts.count == 2 && parts[1].hasPrefix("-") ? Int(parts[1].dropFirst()) ?? 0 : 0
        return Swift.min(20, exponent + (value == value.rounded() && exponent == 0 ? 0 : fraction))
    }

    /// A slider's or stepper's value as a number, or where it starts with
    /// none (its min, or 0) when it isn't one, so it never sticks.
    func number(_ text: String) -> Double {
        if let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite { return value }
        return Double(startingNumber)
    }

    private var startingNumber: Double {
        let low = min ?? 0
        return max.map { Swift.min(low, $0) } ?? low
    }

    /// A stepper's next value, written with no more decimals than its step
    /// and its min have, so 0.1 + 0.2 reads 0.3 and a stepper from 0.05 by
    /// 0.1 goes 0.15, 0.25 (as on desktop).
    func stepped(_ value: Double, up: Bool) -> Double {
        rounded(value + (up ? step : -step))
    }

    /// A value written with no more decimals than the field's step and min.
    func rounded(_ value: Double) -> Double {
        let places = Swift.max(Self.decimals(step), min.map(Self.decimals) ?? 0)
        let scale = pow(10, Double(places))
        return (value * scale).rounded() / scale
    }

    /// A slider's range: min (0 with none) to max (100 with none, or the
    /// value when it's past that, as on desktop).
    func sliderRange(_ value: Double) -> ClosedRange<Double> {
        let low = min ?? 0
        let high = Swift.max(low, max ?? Swift.max(100, value))
        return low...high
    }

    /// Compiled once: a tap button checks every number field each time
    /// its row draws (issue 2150).
    private static let numberPattern = try! NSRegularExpression(pattern: #"^-?[0-9]+(\.[0-9]+)?$"#)

    /// A number field's text as the schema writes it (a comma, as a
    /// German or French keypad types it, read as the decimal point), or nil
    /// when it isn't a number within min and max, which the host would drop.
    /// Left empty, it's empty.
    func numberText(_ text: String) -> String? {
        let number = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if number.isEmpty { return "" }
        guard Self.numberPattern.firstMatch(in: number, range: NSRange(number.startIndex..., in: number)) != nil,
              let value = Double(number) else { return nil }
        if let min, value < min { return nil }
        if let max, value > max { return nil }
        return number
    }

    /// The range a number field takes, written with its own numbers, for
    /// the hint under one that's out of it.
    var numberRange: String {
        func written(_ value: Double) -> String {
            value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
        }
        switch (min, max) {
        case let (low?, high?): return "\(written(low)) – \(written(high))"
        case let (low?, nil): return "≥ \(written(low))"
        case let (nil, high?): return "≤ \(written(high))"
        case (nil, nil): return "123"
        }
    }

    /// What it starts filled in with: a toggle starts off; a date with no
    /// day holds none, and shows Not set until one is picked, so a tap
    /// never sends a day the user didn't choose.
    var startingValue: String {
        // A slider or stepper starts within its ends, so what it shows is what a tap sends.
        if input == .slider || input == .stepper {
            // With no value too: a slider with a max below 0 and no min starts at 0, as it shows.
            let given = value.flatMap { Double($0) }.flatMap { $0.isFinite ? $0 : nil } ?? startingNumber
            let low = min ?? (input == .slider ? 0 : -Double.infinity)
            return Self.written(Swift.min(Swift.max(given, low), Swift.max(low, max ?? .infinity)))
        }
        if let value { return value }
        switch input {
        case .toggle: return "off"
        case .slider, .stepper: return Self.written(startingNumber)
        case .date, .text, .choice, .number, .segmented: return ""
        }
    }
}

struct RichElement: Equatable, Hashable {
    enum Kind: String { case text, metric, badge, icon, image, progress, divider, field, button, chart, table }
    enum Role: String { case heading, body, caption, mono }

    let kind: Kind
    let text: String?
    let role: Role
    let tone: RichTone
    let value: String?
    let label: String?
    let change: String?
    let symbol: String?
    let url: URL?
    let imageSource: RichCardImageSource?
    let progress: Double?
    let field: RichField?
    let button: RichButton?
    let chart: RichChart?
    let table: RichTable?
    /// Its place in its section's items, as the card's code names it
    /// ("sections.S.items.I"), however many before it couldn't be drawn.
    let place: Int

    init?(json: [String: Any], place: Int = 0) {
        guard let kind = (json["kind"] as? String).flatMap(Kind.init(rawValue:)) else { return nil }
        self.kind = kind
        self.place = place
        text = json["text"] as? String
        role = (json["role"] as? String).flatMap(Role.init(rawValue:)) ?? .body
        tone = RichTone(json: json["tone"])
        value = json["value"] as? String
        label = json["label"] as? String
        change = json["change"] as? String
        symbol = json["symbol"] as? String
        let source = kind == .image ? RichCardImageSource(urlValue: json["url"], mtimeValue: json["mtime"]) : nil
        imageSource = source
        if case .remote(let remoteURL) = source {
            url = remoteURL
        } else {
            url = RichJSON.webURL(json["url"]).flatMap { $0.scheme?.lowercased() == "https" ? $0 : nil }
        }
        progress = (json["progress"] as? NSNumber)?.doubleValue
        field = kind == .field ? RichField(json: json) : nil
        button = kind == .button ? RichButton(json: json, place: place) : nil
        chart = kind == .chart ? RichChart(json: json["chart"]) : nil
        table = kind == .table ? RichTable(json: json["table"], allowsNoRows: true) : nil
        switch kind {
        case .text, .badge: guard text != nil else { return nil }
        case .metric: guard value != nil else { return nil }
        case .icon: guard symbol != nil else { return nil }
        case .image: guard imageSource != nil else { return nil }
        case .progress: guard progress != nil else { return nil }
        case .divider: break
        case .field: guard field != nil else { return nil }
        case .button: guard button != nil else { return nil }
        case .chart: guard chart != nil else { return nil }
        case .table: guard table != nil else { return nil }
        }
    }
}

struct RichSection: Equatable, Hashable {
    enum Layout: String { case column, row, grid, tabs }

    let layout: Layout
    /// Folded until the card is opened.
    let more: Bool
    let elements: [RichElement]
    /// Its name, for a later section to sit inside (`in`).
    let id: String?
    /// The earlier section it sits inside, after that one's own elements.
    let parent: String?
    /// grid: its columns, 2 to 4.
    let columns: Int
    /// Inside a tabs section: its tab's label.
    let label: String?
    /// Its place in the card's sections, as the card's code names it.
    let place: Int

    var row: Bool { layout == .row }

    init?(json: [String: Any], place: Int = 0) {
        layout = (json["layout"] as? String).flatMap(Layout.init(rawValue:)) ?? .column
        more = json["more"] as? Bool ?? false
        elements = (json["items"] as? [[String: Any]] ?? []).enumerated().compactMap { RichElement(json: $1, place: $0) }
        id = json["id"] as? String
        parent = json["in"] as? String
        columns = Swift.min(4, Swift.max(2, (json["columns"] as? Int) ?? 2))
        label = json["label"] as? String
        self.place = place
        // A section with nothing of its own may still hold others.
        guard !elements.isEmpty || id != nil else { return nil }
    }

    /// The card's sections as they nest: each with the sections inside it,
    /// in order. An `in` naming no earlier section puts it at the top, as
    /// the host does (and desktop's sectionTree).
    static func tree(_ sections: [RichSection]) -> [RichSectionNode] {
        var owner: [Int] = []
        var named: [String: Int] = [:]
        for (index, section) in sections.enumerated() {
            owner.append(section.parent.flatMap { named[$0] } ?? -1)
            if let id = section.id, named[id] == nil { named[id] = index }
        }
        func inside(_ parent: Int) -> [RichSectionNode] {
            sections.indices.filter { owner[$0] == parent }.map { RichSectionNode(section: sections[$0], inside: inside($0)) }
        }
        return inside(-1)
    }
}

/// A section with the sections inside it.
struct RichSectionNode: Equatable, Hashable {
    let section: RichSection
    let inside: [RichSectionNode]
}

// MARK: - Taps

/// What a card's send and tap buttons go through: the open chat's, while a
/// message can go. Nil where they can't (a group room, the call screen,
/// the saved copy, a chat on its way), where only open and copy work.
struct RichCardActionContext {
    /// The ids the chat is known by, which the tap names to the host.
    let sessionIDs: [String]
    /// The open chat itself, its dashboard, profile and durable id
    /// (AppState.richCardChat): what's typed in or tapped on one chat's card
    /// never shows on the same card in another (RichCardFieldMemory,
    /// RichCardTapMemory), and a tap's message goes only to it. A runtime id
    /// rotating keeps the chat; one another chat comes to share doesn't
    /// carry it, as for a waiting send.
    let chat: String
    /// A send or tap can go now: Hermes is free and connected and the
    /// composer is on, as for a board's follow-ups.
    let canSend: Bool
    /// Holds the composer's draft: a send or tap waits for an empty one, as
    /// a follow-up does, since it goes in the draft's place.
    let composer: PredictiveStore?
    /// Sends a message as the user's.
    let send: @MainActor (_ text: String) -> Void
    /// Posts the tap, then sends the user's message about it; nil when the
    /// plugin has no /boards/taps.
    let tap: (@MainActor (_ body: [String: Any], _ message: String) async throws -> Void)?
    /// Whether two `chat` values are one chat: a new chat's runtime id
    /// giving way to its durable one keeps what was typed on its cards.
    var sameChat: @MainActor (_ old: String, _ new: String) -> Bool = { $0 == $1 }
    /// The profile whose store owns this chat's host state (for a Bot Chat,
    /// the bot's own profile rather than the workspace profile encoded in `chat`).
    var storeProfile: String? = nil
    /// Where an interactive card keeps its state (CardProgram): the chat's
    /// host, while its plugin has /boards/card-state; nil otherwise, and the
    /// card's code starts from the card's own values each time.
    var cardState: RichCardStateAccess? = nil
    /// Where a card a reply writes is compiled (ReplyCards): the chat's
    /// host, while its plugin has /boards/ui; nil otherwise, and the block
    /// shows as the code it is.
    var replyCards: ReplyCardAccess? = nil
    /// Where a card is kept as a Live Page (KeepCardButton): the chat's
    /// host, while its plugin has "card-pages".
    var keeping: CardKeeping? = nil
    /// Where a card's words and tables are written (ExportCardMenu), while
    /// that host's plugin has "card-export".
    var exports: CardExportAccess? = nil
    /// False on a kept card's page, which has no chat for a send to go to:
    /// its send buttons are left out.
    var sends = true

    static let capability = "card-taps"
    /// The plugin forgets a tap whose message didn't go (DELETE
    /// /boards/taps?id=, plugin 0.140.2).
    static let dropCapability = "card-tap-drop"
    static let path = "/api/plugins/conduit_push/boards/taps"

    static func dropPath(profile: String, id: String) -> String {
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "profile", value: profile), URLQueryItem(name: "id", value: id)]
        return path + "?" + (components.percentEncodedQuery ?? "")
    }

    static func tapPath(profile: String) -> String {
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "profile", value: profile)]
        return path + "?" + (components.percentEncodedQuery ?? "")
    }

    /// The message the user sends with a tap: what they tapped and on what.
    /// The title goes only while the message stays a plain one (a title
    /// naming a file would make it a reference).
    static func message(label: String, title: String?) -> String {
        guard let title, !title.isEmpty, RichCardSchema.isPlainMessage("\(label) · \(title)") else { return label }
        return "\(label) · \(title)"
    }

    /// Whether the message about a tap the host took may go now: only to
    /// the chat and profile it was tapped in, while the composer is on and
    /// holds no draft and nothing staged (the message goes in the draft's
    /// place and would take a staged photo along, so words typed or a photo
    /// added while the tap was on its way keep the button tappable instead).
    static func mayFollowUp(tappedIn chat: String, openChat: String?, composerIsEnabled: Bool,
                            draft: String, stagedAttachments: Bool = false,
                            sameChat: (String, String) -> Bool = { $0 == $1 }) -> Bool {
        composerIsEnabled && openChat.map { sameChat(chat, $0) } == true
            && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !stagedAttachments
    }

    /// The `chat` of a chat by its durable id on a dashboard's profile, or
    /// nil without one.
    static func chat(dashboard: String, profile: String, sessionID: String?) -> String? {
        guard let sessionID, !sessionID.isEmpty else { return nil }
        return "\(dashboard)\u{1F}\(profile)\u{1F}\(sessionID)"
    }

    /// A `chat` value's dashboard, profile and session id.
    static func parts(_ chat: String) -> (dashboard: String, profile: String, sessionID: String)? {
        let parts = chat.split(separator: "\u{1F}", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !parts[2].isEmpty else { return nil }
        return (parts[0], parts[1], parts[2])
    }
}

private struct RichCardActionContextKey: EnvironmentKey {
    static let defaultValue: RichCardActionContext? = nil
}

private struct RichCardHostDashboardKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    /// The open chat's way to send from a card; nil where only open and
    /// copy buttons work.
    var richCardActions: RichCardActionContext? {
        get { self[RichCardActionContextKey.self] }
        set { self[RichCardActionContextKey.self] = newValue }
    }

    /// The dashboard whose Hermes kept the cards: where a diff card reads
    /// its long diff and a review card its rounds. A chat's rows set it to
    /// the chat's own dashboard (AppState.richCardHostDashboard), a room's
    /// rows to the room's, the Pulse page to the Pulse it shows, a call's
    /// cards to the call's (voiceCallDashboardID). Nil, where nothing sets
    /// it, reads the one on screen.
    var richCardHostDashboard: UUID? {
        get { self[RichCardHostDashboardKey.self] }
        set { self[RichCardHostDashboardKey.self] = newValue }
    }
}

/// What the user typed in a card's fields and whether it was opened, kept
/// for the session while the card is drawn again (a board's tab switched
/// back to), by the card's normalized JSON and the chat
/// (RichCardActionContext.chat): a changed card starts over, and the same
/// card in another chat starts on its own. Outside a chat nothing is kept.
@MainActor
final class RichCardFieldMemory {
    static let shared = RichCardFieldMemory()
    static let maxCards = 50

    private struct Entry {
        let card: String
        let chat: String
        var values: [String: String]
        var open: Bool
    }

    /// Least recently kept first, so the card being typed in stays.
    private var entries: [Entry] = []

    /// `sameChat` finds what was kept under another of the chat's ids (a
    /// new chat's runtime id before its durable one), even when the card
    /// wasn't drawn as the id changed.
    func kept(card: RichCard, chat: String?,
              sameChat: @MainActor (String, String) -> Bool = { $0 == $1 }) -> (values: [String: String], open: Bool)? {
        guard let chat else { return nil }
        let json = card.normalizedJSON
        return entries.last(where: { $0.card == json && sameChat($0.chat, chat) }).map { ($0.values, $0.open) }
    }

    func keep(card: RichCard, chat: String?, values: [String: String], open: Bool,
              sameChat: @MainActor (String, String) -> Bool = { $0 == $1 }) {
        guard let chat else { return }
        let json = card.normalizedJSON
        entries.removeAll { $0.card == json && sameChat($0.chat, chat) }
        entries.append(Entry(card: json, chat: chat, values: values, open: open))
        if entries.count > Self.maxCards { entries.removeFirst(entries.count - Self.maxCards) }
    }
}

/// The taps on their way or sent, so a button shows it went until Hermes
/// shows the card again (a new card is new buttons) or two minutes pass
/// once it went. A tap still on its way keeps its spinner however slow.
@MainActor
final class RichCardTapMemory: ObservableObject {
    static let shared = RichCardTapMemory()
    static let holdSeconds: TimeInterval = 120

    enum State: Equatable { case sending, sent }

    @Published private(set) var taps: [String: (state: State, at: Date)] = [:]

    /// A button on a card in a chat: the same card in another chat wasn't
    /// tapped, and its taps are its own.
    static func key(card: RichCard, button: String, chat: String) -> String {
        "\(chat)\u{1F}\(card.normalizedJSON)\u{1F}\(button)"
    }

    /// A button's tap, found under any of its chat's ids: one started while
    /// a new chat had its runtime id still shows (and holds the button)
    /// once the durable id lands, so it can't be tapped twice.
    func state(card: RichCard, button: String, chat: String,
               sameChat: @MainActor (String, String) -> Bool = { $0 == $1 }, now: Date = .now) -> State? {
        if let state = state(Self.key(card: card, button: button, chat: chat), now: now) { return state }
        let suffix = "\u{1F}\(card.normalizedJSON)\u{1F}\(button)"
        for key in taps.keys where key.hasSuffix(suffix) {
            let other = String(key.dropLast(suffix.count))
            if other != chat, sameChat(other, chat), let state = state(key, now: now) { return state }
        }
        return nil
    }

    func state(_ key: String, now: Date = .now) -> State? {
        guard let tap = taps[key], tap.state == .sending || now.timeIntervalSince(tap.at) < Self.holdSeconds else {
            return nil
        }
        return tap.state
    }

    func set(_ key: String, _ state: State?) {
        taps = taps.filter { $0.value.state == .sending || Date.now.timeIntervalSince($0.value.at) < Self.holdSeconds }
        if let state {
            taps[key] = (state: state, at: .now)
            // Nothing else may redraw the button when the hold passes.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.holdSeconds + 0.5))
                self?.objectWillChange.send()
            }
        } else {
            taps[key] = nil
        }
    }
}
