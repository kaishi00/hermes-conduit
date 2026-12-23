//
//  CardProgram.swift
//  Conduit
//
//  An interactive card's code on screen (docs/FEATURE_MAP.md: Cards Hermes
//  shows, stage 1c): a composed card with state or code runs in the card
//  runtime (CardRuntime.swift), one worker per card. Each change the user
//  makes goes to the card's worker, which answers the card as it should now
//  show; a worker that takes too long is stopped, and the card shows as it
//  came, with its code off. What it answers is untrusted: only the values its
//  binds may set are taken, at the places they were, checked as the host
//  checks a card. The card's state is saved on the host once the user stops
//  (a second after the last change), so every Conduit draws the card as they
//  left it and Hermes hears it at the next turn; never a save per frame
//  (Eric, 2026-12-19). Conduit for desktop does the same
//  (desktop src/renderer/src/state/cardRuntime.ts): its rules are these.
//

import Combine
import Foundation

/// How a card's state reaches the chat's host (GET and POST
/// /boards/card-state); nil where nothing is kept (a group room, the saved
/// copy, a plugin without "card-state").
struct RichCardStateAccess {
    /// The states the host kept for the chat, by card key; nil when it
    /// couldn't say.
    let read: @MainActor () async -> [String: Any]?
    /// Saves one card's state: {key, title, state}; the chat's ids go with
    /// it. False when it didn't reach the host, so the change stays to save.
    let save: @MainActor (_ body: [String: Any]) async -> Bool

    static let capability = "card-state"
    static let path = "/api/plugins/conduit_push/boards/card-state"

    static func readPath(profile: String, sessionIDs: [String]) -> String {
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "profile", value: profile)]
            + sessionIDs.prefix(4).map { URLQueryItem(name: "session", value: $0) }
        return path + "?" + (components.percentEncodedQuery ?? "")
    }

    static func savePath(profile: String) -> String {
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "profile", value: profile)]
        return path + "?" + (components.percentEncodedQuery ?? "")
    }
}

// MARK: - What the runtime may change

enum CardCode {
    /// How long a card's worker may take to start and draw it, and to answer
    /// one change. Making the page they share isn't the card's time.
    static let loadLimit: Duration = .milliseconds(2000)
    static let eventLimit: Duration = .milliseconds(500)
    /// How long after the last change a card's state is saved on the host.
    static let saveAfter: Duration = .milliseconds(1000)
    /// How many times the page may go down while a card is being answered
    /// before that card is taken for the cause, and how many times in all a
    /// card starts again while it's on screen.
    static let restartsWhileBusy = 2
    static let restartsInAll = 6

    private static let limits: [String: Int] = ["text": 500, "value": 2000, "change": 40, "label": 80, "target": 1000]
    private static let tones: Set<String> = ["neutral", "accent", "good", "warning", "bad"]

    static func isBool(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return value is Bool }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// A finite number, never a true or false.
    static func number(_ value: Any?) -> Double? {
        guard let value, !isBool(value), let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    static func bool(_ value: Any?) -> Bool? {
        guard isBool(value) else { return nil }
        return (value as? NSNumber)?.boolValue ?? (value as? Bool)
    }

    /// The first `count` characters as the host counts them (code points).
    static func prefix(_ text: String, _ count: Int) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.prefix(count))
        return String(scalars)
    }

    private static func dictionaries(_ value: Any?) -> [[String: Any]] {
        (value as? [Any] ?? []).map { $0 as? [String: Any] ?? [:] }
    }

    /// An element as the runtime drew it, keeping only what the card's binds
    /// (and a field's value) may change, checked.
    static func checkedElement(_ original: [String: Any], drawn: Any?) -> [String: Any] {
        guard let answer = drawn as? [String: Any] else { return original }
        var out = original
        var bound = Set(dictionaries(original["bind"]).compactMap { $0["to"] as? String })
        if original["kind"] as? String == "field" { bound.insert("value") }
        for key in bound {
            let value = answer[key]
            if key == "labels" || key == "values" {
                out["chart"] = checkedChart(original["chart"], drawn: answer["chart"], bound: bound)
            } else if key == "rows" {
                out["table"] = checkedTable(original["table"], drawn: answer["table"])
            } else if key == "progress" {
                if let number = number(value) { out["progress"] = Swift.min(1, Swift.max(0, number)) }
            } else if key == "tone" {
                if let tone = value as? String, tones.contains(tone) { out["tone"] = tone }
            } else if let limit = limits[key], let text = value as? String {
                // Trimmed, a space between two words would go as it's typed.
                let typing = key == "value" && original["kind"] as? String == "field"
                    && original["input"] as? String == "text"
                let words = typing
                    ? prefix(RichCardSchema.cleanTyped(text), limit)
                    : prefix(RichCardSchema.cleanText(text), limit).trimmingCharacters(in: .whitespacesAndNewlines)
                if words.isEmpty, key != "value" { continue }
                // A send's message and a tap's label are the user's own words:
                // never a command, as the host checks.
                let action = original["action"] as? String
                if (key == "target" && action == "send") || (key == "label" && action == "tap"),
                   !RichCardSchema.isPlainMessage(words) { continue }
                out[key] = words
            }
        }
        return out
    }

    /// The sizes card-schema.json gives a chart and a table.
    private static let maxPoints = 60, maxLabel = 24, maxChartValue = 1e12, maxRows = 50, maxCell = 80

    private static func words(_ value: Any, _ limit: Int) -> String? {
        (value as? String).map { prefix(RichCardSchema.cleanText($0), limit).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// A chart's bound labels or values as the runtime worked them out, the
    /// rest as it came: one value for each label, or the whole chart as it came.
    static func checkedChart(_ original: Any?, drawn: Any?, bound: Set<String>) -> Any? {
        guard var chart = original as? [String: Any], let answer = drawn as? [String: Any],
              let given = (bound.contains("labels") ? answer : chart)["labels"] as? [Any], !given.isEmpty, given.count <= maxPoints else { return original }
        let labels = given.compactMap { words($0, maxLabel) }
        var series = dictionaries(chart["series"])
        let lines = bound.contains("values") ? dictionaries(answer["series"]) : series
        guard labels.count == given.count, lines.count == series.count else { return original }
        for (place, line) in lines.enumerated() {
            let raw = line["values"] as? [Any] ?? []
            let values = raw.compactMap(number).filter { abs($0) <= maxChartValue }
            guard raw.count == labels.count, values.count == raw.count else { return original }
            series[place]["values"] = values
        }
        chart["labels"] = labels
        chart["series"] = series
        return chart
    }

    /// A bound table's rows as the runtime worked them out, each as wide as
    /// the table, or the table as it came.
    static func checkedTable(_ original: Any?, drawn: Any?) -> Any? {
        guard var table = original as? [String: Any], let given = (drawn as? [String: Any])?["rows"] as? [Any],
              given.count <= maxRows else { return original }
        let width = (table["columns"] as? [Any])?.count ?? 0
        let rows = given.map { ($0 as? [Any] ?? []).compactMap { words($0, maxCell) } }
        guard rows.allSatisfy({ $0.count == width }), zip(rows, given).allSatisfy({ $0.count == ($1 as? [Any])?.count }) else { return original }
        table["rows"] = rows
        return table
    }

    /// The card as its code drew it: the card as it came, with each
    /// element's bound values from the runtime's answer.
    static func checkedCard(_ card: [String: Any], drawn: Any?) -> [String: Any] {
        let answer = drawn as? [String: Any] ?? [:]
        let sections = answer["sections"] as? [Any] ?? []
        let actions = answer["actions"] as? [Any] ?? []
        var out = card
        if card["sections"] is [Any] {
            out["sections"] = dictionaries(card["sections"]).enumerated().map { place, section in
                let items = (sections.indices.contains(place) ? sections[place] as? [String: Any] : nil)?["items"] as? [Any] ?? []
                var checked = section
                checked["items"] = dictionaries(section["items"]).enumerated().map { index, item in
                    checkedElement(item, drawn: items.indices.contains(index) ? items[index] : nil)
                }
                return checked
            }
        }
        if card["actions"] is [Any] {
            out["actions"] = dictionaries(card["actions"]).enumerated().map { index, button in
                checkedElement(button, drawn: actions.indices.contains(index) ? actions[index] : nil)
            }
        }
        return out
    }

    /// A card with what its user put in the fields no state value holds,
    /// taken from the card drawn before it, by the field's id.
    static func withFields(_ card: [String: Any], from before: [String: Any]?) -> [String: Any] {
        var values: [String: String] = [:]
        for section in dictionaries(before?["sections"]) {
            for item in dictionaries(section["items"]) where item["kind"] as? String == "field" {
                if let id = item["id"] as? String, let value = item["value"] as? String { values[id] = value }
            }
        }
        guard !values.isEmpty, card["sections"] is [Any] else { return card }
        var out = card
        out["sections"] = dictionaries(card["sections"]).map { section in
            var section = section
            section["items"] = dictionaries(section["items"]).map { item in
                guard item["kind"] as? String == "field", let value = (item["id"] as? String).flatMap({ values[$0] }),
                      !dictionaries(item["bind"]).contains(where: { $0["to"] as? String == "value" }) else { return item }
                var item = item
                item["value"] = value
                return item
            }
            return section
        }
        return out
    }

    // MARK: The card's state on the host

    static let stateTypes = ["number", "text", "on", "numbers", "texts"]
    /// The runtime's caps on state values (runtime.js MAX_TEXT, MAX_NUMBERS, MAX_TEXTS, MAX_TEXTS_ITEM).
    private static let maxText = 500, maxNumbers = 200, maxTexts = 100, maxTextsItem = 200

    /// card_state_store.card_key: its live name, else its title, else "card", as the host keeps it.
    static func stateKey(_ card: [String: Any]) -> String {
        for field in ["live", "title"] {
            if let value = card[field] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let cleaned = prefix(RichCardSchema.cleanText(value), 80)
                return String(cleaned.reversed().drop(while: \.isWhitespace).reversed()).lowercased()
            }
        }
        return "card"
    }

    /// The card's declared state values and their types, in its order.
    static func declaredState(_ card: [String: Any]) -> [(name: String, type: String)] {
        dictionaries(card["state"]).compactMap { entry in
            guard let name = entry["name"] as? String, let type = stateTypes.first(where: { entry[$0] != nil }) else { return nil }
            return (name, type)
        }
    }

    /// The runtime's coerce: a value of its declared type, or nothing. The
    /// answer comes from the card's own worker, so it's checked.
    static func coerced(_ type: String, _ value: Any?) -> Any? {
        switch type {
        case "number":
            return number(value)
        case "text":
            return (value as? String).map { String($0.utf16.prefix(maxText)) ?? prefix($0, maxText) }
        case "on":
            return bool(value)
        case "numbers":
            guard let items = value as? [Any] else { return nil }
            let numbers = items.prefix(maxNumbers).map { number($0) }
            return numbers.allSatisfy { $0 != nil } ? numbers.compactMap { $0 } : nil
        case "texts":
            guard let items = value as? [Any] else { return nil }
            let texts = items.prefix(maxTexts).map { $0 as? String }
            guard texts.allSatisfy({ $0 != nil }) else { return nil }
            return texts.compactMap { $0 }.map { String($0.utf16.prefix(maxTextsItem)) ?? prefix($0, maxTextsItem) }
        default:
            return nil
        }
    }

    /// The runtime's state in the card's own shape, as the host keeps it:
    /// `[{name, number|text|on|numbers|texts}]`.
    static func stateEntries(_ card: [String: Any], state: Any?) -> [[String: Any]] {
        let values = state as? [String: Any] ?? [:]
        return declaredState(card).compactMap { name, type in
            guard values[name] != nil, let value = coerced(type, values[name]) else { return nil }
            return ["name": name, type: value]
        }
    }

    /// A state the host kept, as the runtime takes it: by name.
    static func savedState(_ entries: Any?) -> [String: Any] {
        var saved: [String: Any] = [:]
        for entry in dictionaries(entries) {
            if let name = entry["name"] as? String, let type = stateTypes.first(where: { entry[$0] != nil }) {
                saved[name] = entry[type]
            }
        }
        return saved
    }

    /// An answer the runtime drew: a card and its state. One with only
    /// errors (nothing loaded yet) changes nothing.
    static func drawnBy(_ answer: [String: Any]?) -> Bool {
        answer?["card"] is [String: Any] && answer?["state"] is [String: Any]
    }

    /// Each named state value as the card starts it, written out.
    static func starts(_ card: [String: Any], of names: [String]) -> [String: String] {
        let entries = dictionaries(card["state"]).compactMap { entry -> (String, String)? in
            guard let name = entry["name"] as? String, names.contains(name) else { return nil }
            return (name, sortedJSON([entry]))
        }
        return Dictionary(entries, uniquingKeysWith: { first, _ in first })
    }

    static func sortedJSON(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}

// MARK: - A card on screen

/// Runs a card's code while it's on screen, saving its state on the chat's host.
@MainActor
final class CardProgram: ObservableObject {
    /// The card as its code draws it now; nil while it starts (or with no code).
    @Published private(set) var drawn: RichCard?
    /// The code stopped (it took too long, or failed): the card shows as it
    /// came, its run buttons off.
    @Published private(set) var stopped = false
    /// Counts the code's answers, so a field catches up with one even when
    /// the card it drew is the same (a change the code refused).
    @Published private(set) var answers = 0

    private var card: RichCard?
    private var json: [String: Any] = [:]
    private var access: RichCardStateAccess?
    /// The state values a tool's answer gives the card.
    private var filled: [String] = []
    private var worker: String?
    private var next = 0
    private var queue: Task<Void, Never>?
    private var awaiting: [Int: CheckedContinuation<[String: Any]?, Never>] = [:]
    /// Each field's newest change not answered yet, by field id.
    private var pending: [String: Int] = [:]
    /// Counts the changes and taps made in any card, so those one card hands
    /// to another keep their order.
    private static var changes = 0
    static func nextChange() -> Int {
        changes += 1
        return changes
    }
    /// The state the code last answered with: where a card starts again
    /// after the web process went down.
    private var lastState: [String: Any]?
    /// Saves this card's state on its chat's host; made once the load
    /// answers, and let go (its last save sent) when the card goes.
    private var saver: CardStateSaver?
    /// The host's kept state couldn't be read when the card last started, so
    /// it saves nothing until a start that reads it.
    private var hostUnread = false
    /// The page's losses since the card came on screen: all of them, and
    /// those that caught this card's code working.
    private var losses = 0
    private var busyLosses = 0
    /// Asks the code is working on: not one still waiting for the page.
    private var asking = 0
    /// What's kept of a card a reply is still writing, for the card it
    /// grows into (GrowingCards); nil for any other.
    private var growing: GrowingCard?
    private let runtime: any CardRuntimeHosting

    init(runtime: (any CardRuntimeHosting)? = nil) {
        self.runtime = runtime ?? CardRuntime.shared
    }

    /// A view can go without saying so (its window closed): the worker still
    /// stops, and a save waiting still goes.
    deinit {
        let runtime = runtime, worker = worker, saver = saver
        guard worker != nil || saver != nil else { return }
        Task { @MainActor in
            if let worker { runtime.forget(worker) }
            saver?.flush()
        }
    }

    /// Whether the code is running and drew the card: its run buttons work.
    var running: Bool { drawn != nil && !stopped }

    /// Whether a field's change goes to the code: once it's started, until it
    /// stops; one made while it loads waits for the load.
    var takesChanges: Bool { worker != nil && !stopped }

    /// A field changed by the user whose newest change the code hasn't
    /// answered: the field shows what was typed, not what was drawn.
    func isPending(_ fieldID: String) -> Bool { pending[fieldID] != nil }

    /// Starts the card's code (again, after the card or the chat changed).
    /// A card a reply is still writing (`growing`) goes on from `before`,
    /// what it was, and shows that until the new one is drawn; any other
    /// starts over. `filled` names the state values a tool's answer gives
    /// it: one the host kept never sets them back, nor one held from before
    /// the answer came. What the user set since does.
    func start(_ card: RichCard, access: RichCardStateAccess?, growing: GrowingCard? = nil, from before: GrowingCard? = nil,
               filled: [String] = []) {
        // One started again as it is (its chat's host begins to keep card
        // state) goes on with what its own code hadn't answered.
        let earlier = before ?? growing
        let unanswered = earlier?.unanswered ?? [:]
        let typing = earlier?.held ?? []
        let runs = earlier?.runs ?? []
        growing?.runs = []
        // A change on its way to the host still goes a second after the last
        // one, and again if it fails: here as the card grows, or from the
        // settled row that takes its place, so one saver has them in order.
        let saving = before?.saver.flatMap { $0.isSettled ? nil : $0 }
        let savedAs = before?.savedAs
        before?.handOver()
        if saver === saving { saver = nil }
        end()
        self.growing = growing
        growing?.leftAt = nil
        self.card = card
        self.access = access
        self.filled = filled
        json = (card.normalizedJSON.data(using: .utf8)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        if let saving {
            if CardCode.stateKey(json) == savedAs { saver = saving } else { saving.flush() }
        }
        growing?.saver = saver
        growing?.savedAs = CardCode.stateKey(json)
        losses = 0
        busyLosses = 0
        hostUnread = false
        lastState = nil
        stopped = false
        let held = before?.drawn == nil ? nil : before
        let gives = CardCode.starts(json, of: filled)
        let given = filled.filter { held?.filled[$0] == nil || held?.filled[$0] != gives[$0] }
        if let held {
            // What it held is this card's until its own code answers.
            growing?.drawn = held.drawn
            // Less what a tool gives now, so a start before that answer brings no old value back.
            growing?.state = held.state.filter { !given.contains($0.key) }
            growing?.declared = held.declared
            growing?.hostUnread = held.hostUnread
            if drawn == nil { drawn = held.drawn.flatMap { RichCard(normalized: $0, id: card.id) } }
        } else {
            drawn = nil
        }
        launch(again: nil, grownFrom: held, given: given)
        growing?.filled = gives
        // A change made as the card grew goes to its code again: a place in
        // it never moves as more of the card is written. Changes and taps go
        // in the order the user made them.
        let changed = unanswered.map { fieldID, change in
            (at: change.at, send: { self.change(path: change.path, fieldID: fieldID, value: change.value) })
        }
        let tapped = runs.map { tap in (at: tap.id, send: { self.run(path: tap.path) }) }
        for made in (changed + tapped).sorted(by: { $0.at < $1.at }) { made.send() }
        for fieldID in typing { hold(fieldID: fieldID) }
    }

    /// Stops the card's code; a save waiting goes now.
    func end() {
        stopWorker()
        saver?.flush()
        saver = nil
        card = nil
        growing?.leftAt = Date()
    }

    /// A field's new value, at its place in the card ("sections.0.items.1").
    func change(path: String, fieldID: String, value: String) {
        let mine = Self.nextChange()
        pending[fieldID] = mine
        let growing = growing
        growing?.unanswered[fieldID] = (path, value, mine)
        growing?.held.remove(fieldID)
        send(["path": path, "value": value]) { [weak self] heard in
            guard let self, self.pending[fieldID] == mine else { return }
            self.pending[fieldID] = nil
            if heard { growing?.unanswered[fieldID] = nil }
        }
    }

    /// A run button tapped, at its place ("actions.0").
    func run(path: String) {
        let mine = Self.nextChange()
        let growing = growing
        growing?.runs.append((mine, path))
        send(["path": path]) { heard in
            if heard { growing?.runs.removeAll { $0.id == mine } }
        }
    }

    // MARK: The worker

    /// `again` is the state the card last had, when the page went down under
    /// it. The host is read then too, as another device may have changed the
    /// card since: what it keeps wins, unless a change made here still waits
    /// to be saved. A host that can't say leaves the card on its own state,
    /// saving nothing, as when a first read fails: the host may hold a newer
    /// one that a save would replace whole.
    ///
    /// `grownFrom` is the card this one grew from as its reply was written:
    /// it goes on from the values that one held, and the host is read only
    /// for a value it didn't have. `given` names those a tool's answer gave
    /// since: they're the card's, not what that one held.
    private func launch(again: [String: Any]?, grownFrom before: GrowingCard? = nil,
                        given: [String] = []) {
        guard let card else { return }
        let worker = UUID().uuidString
        self.worker = worker
        runtime.listen(worker) { [weak self] reply in self?.heard(reply, from: worker) }
        let json = self.json
        let access = self.access
        let declared = CardCode.declaredState(json).map { "\($0.name) \($0.type)" }
        let held = before.map { (state: $0.state, drawn: $0.drawn, declared: $0.declared, unread: $0.hostUnread) }
        // The load is asked first, so a change made while the saved state
        // is read waits for it.
        enqueue { [weak self] in
            var saved = again
            var unread = false
            var fromHost = false
            // A restarted card with a change on its way to the host goes on
            // from its own state.
            let readsHost = again == nil || self?.saver?.isSettled != false
            if let held, held.declared == declared {
                unread = held.unread
            } else if readsHost, let access, !CardCode.declaredState(json).isEmpty {
                if let states = await access.read() {
                    if let kept = states[CardCode.stateKey(json)] {
                        // Never the host's for a value a tool gave: this
                        // card's own, once it had one.
                        let filled = self?.filled ?? []
                        saved = CardCode.savedState(kept).filter { !filled.contains($0.key) }
                            .merging((again ?? [:]).filter { filled.contains($0.key) }) { _, own in own }
                        fromHost = true
                    }
                } else {
                    unread = true
                }
            }
            guard let self, self.worker == worker else { return }
            // A save replaces the card's whole state on the host, so a card
            // whose kept state couldn't be read saves nothing: its first
            // change would put every untouched field back to its default, or
            // to what it was before another device's change.
            if readsHost {
                self.hostUnread = unread
                if unread {
                    self.saver = nil
                    self.growing?.saver = nil
                }
            }
            var loaded = json
            if let held {
                saved = (saved ?? [:]).merging(held.state.filter { !given.contains($0.key) }) { _, own in own }
                loaded = CardCode.withFields(json, from: held.drawn)
            }
            self.growing?.declared = declared
            self.growing?.hostUnread = unread
            var message: [String: Any] = ["op": "load", "card": loaded]
            if let saved { message["saved"] = saved }
            let answer = await self.ask(worker, message, limit: CardCode.loadLimit)
            guard self.worker == worker else { return }
            guard CardCode.drawnBy(answer), let answer else { return self.fail(card) }
            // The values it starts with are kept already, or the card's own:
            // only the user's changes are saved (a read that failed never
            // resets what the host kept).
            let written = CardCode.sortedJSON(CardCode.stateEntries(json, state: answer["state"]))
            if self.saver == nil, !self.hostUnread, let access {
                self.saver = CardStateSaver(access: access, kept: written)
                self.growing?.saver = self.saver
            } else if again != nil, fromHost {
                self.saver?.hostHas(written)
            }
            self.answered(answer)
        }
    }

    /// `done` says whether the code heard it: not when its worker was stopped
    /// first, as a card that grows in another row's does.
    private func send(_ event: [String: Any], done: @escaping (_ heard: Bool) -> Void) {
        guard let worker, !stopped, let card else { return done(true) }
        enqueue { [weak self] in
            guard let self else { return }
            let answer = await self.ask(worker, ["op": "event", "event": event], limit: CardCode.eventLimit)
            // One that took too long was heard, and stopped the card: sent to
            // the card it grows into, it would stop that one too.
            done(self.worker == worker)
            guard self.worker == worker else { return }
            guard let answer else { return self.fail(card) }
            // An answer with only errors changes nothing, and the field shows
            // what was drawn last.
            if CardCode.drawnBy(answer) { self.answered(answer) } else { self.answers += 1 }
        }
    }

    /// One ask at a time, in order.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = queue
        queue = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    private func ask(_ worker: String, _ message: [String: Any], limit: Duration) async -> [String: Any]? {
        guard self.worker == worker, !stopped else { return nil }
        // The page may be starting (the first card's makes it), with a limit of
        // its own: the card's time counts once it's up.
        guard await runtime.prepare(), self.worker == worker, !stopped else { return nil }
        asking += 1
        defer { asking -= 1 }
        next += 1
        let id = next
        var message = message
        message["id"] = id
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            // Too long: the ask comes back empty, and the card stops (fail).
            guard !Task.isCancelled, let self else { return }
            self.resume(id, with: nil)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            awaiting[id] = continuation
            Task { @MainActor in
                if await !self.runtime.post(worker, message: message) { self.resume(id, with: nil) }
            }
        }
    }

    private func resume(_ id: Int, with answer: [String: Any]?) {
        awaiting.removeValue(forKey: id)?.resume(returning: answer)
    }

    private func resumeAll() {
        let all = awaiting
        awaiting = [:]
        all.values.forEach { $0.resume(returning: nil) }
    }

    private func heard(_ reply: CardRuntime.Reply, from worker: String) {
        guard self.worker == worker else { return }
        switch reply {
        case .answer(let answer):
            if let id = (answer["id"] as? NSNumber)?.intValue { resume(id, with: answer) }
        case .failed:
            resumeAll()
            if let card { fail(card) }
        case .pageLost:
            // Any card can take the page down for all of them: one whose
            // code was working when it went may be the cause, so it starts
            // again only so often. One that was idle isn't counted, but for a
            // limit in all (code can run on a timer of its own).
            guard let card else { return resumeAll() }
            losses += 1
            if asking > 0 { busyLosses += 1 }
            guard losses <= CardCode.restartsInAll, busyLosses <= CardCode.restartsWhileBusy else {
                resumeAll()
                return fail(card)
            }
            self.worker = nil
            resumeAll()
            launch(again: lastState)
        }
    }

    private func stopWorker() {
        if let worker { runtime.forget(worker) }
        worker = nil
        resumeAll()
        pending = [:]
    }

    private func fail(_ card: RichCard) {
        stopWorker()
        stopped = true
        drawn = card
        growing?.drawn = nil
    }

    private func answered(_ answer: [String: Any]) {
        guard let card else { return }
        let checked = CardCode.checkedCard(json, drawn: answer["card"])
        drawn = RichCard(normalized: checked, id: card.id) ?? card
        answers += 1
        let state = answer["state"] as? [String: Any]
        lastState = state
        growing?.drawn = checked
        growing?.state = state ?? [:]
        guard let saver else { return }
        let entries = CardCode.stateEntries(json, state: state)
        var body: [String: Any] = ["key": CardCode.stateKey(json), "state": entries]
        if let title = json["title"] as? String { body["title"] = title }
        saver.want(body, written: CardCode.sortedJSON(entries))
    }

    /// Marks a field the user is still typing (a number not yet one): the
    /// code's answer to an earlier change doesn't overwrite it.
    func hold(fieldID: String) {
        pending[fieldID] = Self.nextChange()
        growing?.unanswered[fieldID] = nil
        growing?.held.insert(fieldID)
    }
}

/// One card's saves on its chat's host: a second after the last change, one
/// at a time, the newest state once the one on its way lands, and only what
/// the host doesn't have yet. Its key and chat are fixed when it's made. A
/// card that replaces another makes its own, unless the other's still has a
/// change to save: that one goes along in the growing card, so its saves stay
/// in order.
@MainActor
final class CardStateSaver {
    private let access: RichCardStateAccess
    /// What the host has, as the card's entries written out.
    private var kept: String?
    private var waiting: (body: [String: Any], written: String)?
    private var timer: Task<Void, Never>?
    private var due = false
    private var inFlight = false

    init(access: RichCardStateAccess, kept: String?) {
        self.access = access
        self.kept = kept
    }

    /// Nothing here waits to reach the host, or is on its way.
    var isSettled: Bool { waiting == nil && !inFlight }

    /// The host was read again: what it has now.
    func hostHas(_ written: String) {
        kept = written
    }

    /// The newest state to keep; saved a second from now.
    func want(_ body: [String: Any], written: String) {
        timer?.cancel()
        timer = nil
        due = false
        // Back to what's kept, with nothing on its way that would undo it.
        if written == kept, !inFlight {
            waiting = nil
            return
        }
        waiting = (body, written)
        timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: CardCode.saveAfter)
            guard !Task.isCancelled, let self else { return }
            self.timer = nil
            self.due = true
            self.send()
        }
    }

    /// The card goes: what waits is sent now (after one on its way).
    func flush() {
        timer?.cancel()
        timer = nil
        due = true
        send()
    }

    private func send() {
        guard due, !inFlight, let next = waiting else { return }
        waiting = nil
        due = false
        inFlight = true
        // The task keeps the saver until its saves are done.
        Task { @MainActor in
            let saved = await self.access.save(next.body)
            self.inFlight = false
            var requeued = false
            if saved {
                self.kept = next.written
            } else if self.waiting == nil {
                // Not kept: it goes again with the next change, or on flush,
                // never in a loop.
                self.waiting = next
                requeued = true
            }
            if self.waiting?.written == self.kept { self.waiting = nil }
            // A newer state whose second is already up goes now.
            if !requeued, self.timer == nil, self.waiting != nil { self.due = true }
            self.send()
        }
    }
}
