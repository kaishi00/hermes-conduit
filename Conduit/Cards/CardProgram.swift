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
    /// How long a card's worker may take to start and draw it, and to answer one change.
    static let loadLimit: Duration = .milliseconds(2000)
    static let eventLimit: Duration = .milliseconds(500)
    /// How long after the last change a card's state is saved on the host.
    static let saveAfter: Duration = .milliseconds(1000)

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
            if key == "progress" {
                if let number = number(value) { out["progress"] = Swift.min(1, Swift.max(0, number)) }
            } else if key == "tone" {
                if let tone = value as? String, tones.contains(tone) { out["tone"] = tone }
            } else if let limit = limits[key], let text = value as? String {
                let words = prefix(RichCardSchema.cleanText(text), limit).trimmingCharacters(in: .whitespacesAndNewlines)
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
    private var worker: String?
    private var next = 0
    private var queue: Task<Void, Never>?
    private var awaiting: [Int: CheckedContinuation<[String: Any]?, Never>] = [:]
    /// Each field's newest change not answered yet, by field id.
    private var pending: [String: Int] = [:]
    private var changes = 0
    /// The state the code last answered with: where a card starts again
    /// after the web process went down.
    private var lastState: [String: Any]?
    private var lastSaved: String?
    private var saving: (task: Task<Void, Never>, body: [String: Any], access: RichCardStateAccess)?
    /// The state last asked to be kept (what the newest answer drew), so a
    /// save that lands after a later change saves again.
    private var desired: String?
    private var inFlight = false
    private var restarted = false

    /// Whether the code is running and drew the card: its run buttons work.
    var running: Bool { drawn != nil && !stopped }

    /// Whether a field's change goes to the code: once it's started, until it
    /// stops; one made while it loads waits for the load.
    var takesChanges: Bool { worker != nil && !stopped }

    /// A field changed by the user whose newest change the code hasn't
    /// answered: the field shows what was typed, not what was drawn.
    func isPending(_ fieldID: String) -> Bool { pending[fieldID] != nil }

    /// Starts the card's code (again, after the card or the chat changed).
    func start(_ card: RichCard, access: RichCardStateAccess?) {
        end()
        self.card = card
        self.access = access
        json = (card.normalizedJSON.data(using: .utf8)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        restarted = false
        lastState = nil
        lastSaved = nil
        desired = nil
        inFlight = false
        stopped = false
        drawn = nil
        launch(saved: nil, readsHost: true)
    }

    /// Stops the card's code; a save waiting goes now.
    func end() {
        stopWorker()
        if let pending = saving {
            pending.task.cancel()
            let body = pending.body
            Task { @MainActor in _ = await pending.access.save(body) }
            saving = nil
        }
        card = nil
    }

    /// A field's new value, at its place in the card ("sections.0.items.1").
    func change(path: String, fieldID: String, value: String) {
        changes += 1
        let mine = changes
        pending[fieldID] = mine
        send(["path": path, "value": value]) { [weak self] in
            if self?.pending[fieldID] == mine { self?.pending[fieldID] = nil }
        }
    }

    /// A run button tapped, at its place ("actions.0").
    func run(path: String) {
        send(["path": path], done: {})
    }

    // MARK: The worker

    private func launch(saved given: [String: Any]?, readsHost: Bool) {
        guard let card else { return }
        let worker = UUID().uuidString
        self.worker = worker
        CardRuntime.shared.listen(worker) { [weak self] reply in self?.heard(reply, from: worker) }
        let json = self.json
        let access = self.access
        // The load is asked first, so a change made while the saved state
        // is read waits for it.
        enqueue { [weak self] in
            var saved = given
            if readsHost, let access, !CardCode.declaredState(json).isEmpty,
               let states = await access.read(), let kept = states[CardCode.stateKey(json)] {
                saved = CardCode.savedState(kept)
            }
            guard let self, self.worker == worker else { return }
            var message: [String: Any] = ["op": "load", "card": json]
            if let saved { message["saved"] = saved }
            let answer = await self.ask(worker, message, limit: CardCode.loadLimit)
            guard self.worker == worker else { return }
            guard CardCode.drawnBy(answer), let answer else { return self.fail(card) }
            // The values it starts with are kept already, or the card's own:
            // only the user's changes are saved (a read that failed never
            // resets what the host kept).
            if readsHost {
                self.lastSaved = CardCode.sortedJSON(CardCode.stateEntries(json, state: answer["state"]))
            }
            self.answered(answer)
        }
    }

    private func send(_ event: [String: Any], done: @escaping () -> Void) {
        guard let worker, !stopped, let card else { return done() }
        enqueue { [weak self] in
            guard let self else { return }
            let answer = await self.ask(worker, ["op": "event", "event": event], limit: CardCode.eventLimit)
            done()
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
                // The time counts the page starting too, so a page that
                // never loads stops the card.
                if await !CardRuntime.shared.post(worker, message: message) { self.resume(id, with: nil) }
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
            // Another card may have taken the page down: this one starts
            // again, once, from the state it last had.
            guard !restarted, card != nil else {
                resumeAll()
                if let card { fail(card) }
                return
            }
            restarted = true
            let state = lastState
            self.worker = nil
            resumeAll()
            // Before its first answer there's nothing kept here: read the host again.
            launch(saved: state, readsHost: state == nil)
        }
    }

    private func stopWorker() {
        if let worker { CardRuntime.shared.forget(worker) }
        worker = nil
        resumeAll()
        pending = [:]
    }

    private func fail(_ card: RichCard) {
        stopWorker()
        stopped = true
        drawn = card
    }

    private func answered(_ answer: [String: Any]) {
        guard let card else { return }
        let checked = CardCode.checkedCard(json, drawn: answer["card"])
        drawn = RichCard(normalized: checked, id: card.id) ?? card
        answers += 1
        let state = answer["state"] as? [String: Any]
        lastState = state
        guard let access else { return }
        let entries = CardCode.stateEntries(json, state: state)
        desired = CardCode.sortedJSON(entries)
        schedule(body(entries), access: access)
    }

    /// The save's whole body, made now: a card that replaces this one never
    /// lends it its key.
    private func body(_ entries: [[String: Any]]) -> [String: Any] {
        var body: [String: Any] = ["key": CardCode.stateKey(json), "state": entries]
        if let title = json["title"] as? String { body["title"] = title }
        return body
    }

    /// Saves the newest state a second after the last change: one save at a
    /// time, and once it lands, another if the state moved on meanwhile.
    private func schedule(_ body: [String: Any], access: RichCardStateAccess) {
        saving?.task.cancel()
        saving = nil
        // Back to what's kept, with nothing on its way: nothing to save.
        guard desired != lastSaved || inFlight else { return }
        let written = desired
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: CardCode.saveAfter)
            guard !Task.isCancelled, let self else { return }
            // One already on its way: this state goes once it lands.
            guard !self.inFlight else {
                self.saving = nil
                return
            }
            self.saving = nil
            self.inFlight = true
            let saved = await access.save(body)
            self.inFlight = false
            // Kept as saved only once the host has it, so a failed save goes
            // again with the next change.
            if saved { self.lastSaved = written }
            if self.desired != self.lastSaved, self.saving == nil, self.card != nil,
               CardCode.stateKey(self.json) == body["key"] as? String, let latest = self.lastState {
                self.schedule(self.body(CardCode.stateEntries(self.json, state: latest)), access: access)
            }
        }
        saving = (task, body, access)
    }

}
