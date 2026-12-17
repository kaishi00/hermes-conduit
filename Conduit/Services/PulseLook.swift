//
//  PulseLook.swift
//  Conduit
//
//  What a Pulse card shows besides its words (plugin 0.150.0,
//  `pulse_looks`): the pick it was made from, checked by the plugin
//  (pulse_picks.py). A shape with its facts (a date, something due, a
//  job's recent runs, a promise in the words it was made, a status, the
//  steps of something underway, a value that moved, someone the user is
//  waiting on, what a watch found, a card body drawn like a chat's conduit_show card, what to
//  know before a calendar entry, or plain words) and at most two actions. The
//  morning brief's card carries its parts the same way: its summary, what's
//  on today, what's still open, and how many of each. A card from an older
//  plugin, or one whose look this build can't read, has none and shows its
//  words as before.
//

import Foundation

/// One line of a prep (pulse_prep.py): what to know, and where it came
/// from: a chat, what Pulse remembers, or the calendar entry's own notes.
struct PulsePrepLine: Equatable {
    enum Source: String {
        case chat, memory, calendar
    }

    let text: String
    let source: Source
    /// The chat's title, the remembered item's words, or the entry's title.
    let title: String

    init?(json: Any) {
        guard let object = json as? [String: Any],
              let source = (object["from"] as? String).flatMap(Source.init(rawValue:)) else { return nil }
        let text = (object["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        self.text = text
        self.source = source
        title = (object["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var symbol: String {
        switch source {
        case .chat: return "bubble.left"
        case .memory: return "sparkles"
        case .calendar: return "calendar"
        }
    }

    /// Where it came from, for VoiceOver, which can't see the symbol.
    var sourceName: String {
        switch source {
        case .chat: return AppLocalization.string("Chat")
        case .memory: return AppLocalization.string("Memory")
        case .calendar: return AppLocalization.string("Calendar")
        }
    }
}

struct PulseLook: Equatable {
    enum State: String {
        case ok, warn, fail
    }

    /// Which way a number going is good news.
    enum Better: String {
        case up, down
    }

    enum Body: Equatable {
        /// A date every year or once (a birthday, an appointment): the day,
        /// what it is and whose.
        case date(day: Date, what: String, whose: String)
        /// Something to get done by a day, or a day and time.
        case due(due: Date, hasTime: Bool, noticed: Date?)
        /// A scheduled job's recent runs, oldest first: true for one that went fine.
        case runs(job: String, results: [Bool])
        /// What someone said they'd do, in their words.
        case promise(said: String, person: String, place: String, when: String)
        case status(label: String, state: State)
        /// Named steps and the one it's at, counted from 0.
        case steps(names: [String], at: Int)
        /// A measured value (plugin `pulse-more-shapes`): what it is, the
        /// value and its unit, and the earlier value, a limit and which way
        /// is good when the context gave them.
        case number(label: String, value: Double, unit: String, was: Double?, limit: Double?, better: Better?)
        /// Someone who owes the user a reply or a thing, and since when.
        case waiting(person: String, what: String, since: Date?)
        /// The answer to something the user asked Hermes to watch for or
        /// find out: what they asked, what was found, and where.
        case found(asked: String, answer: String, place: String)
        /// A card body drawn as a chat's conduit_show card is.
        case drawn(RichCard)
        /// Getting ready for a calendar entry (plugin `pulse-prep`): a few
        /// lines from what the user already has about it, each naming
        /// where it came from.
        case prep(lines: [PulsePrepLine])
        /// The morning brief's parts (pulse_brief.look).
        case brief(summary: String, today: [PulseBriefLine], open: [PulseBriefLine], held: Int)
        case plain
    }

    struct Action: Equatable {
        enum Does: String {
            case ask, open, draft, done, later
        }

        let label: String
        let does: Does
        /// ask: the words for the chat's composer. draft: the message to
        /// send someone. open: the link.
        let value: String

        init?(json: Any) {
            guard let object = json as? [String: Any],
                  let does = (object["does"] as? String).flatMap(Does.init(rawValue:)) else { return nil }
            let label = (object["label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let value: String
            switch does {
            case .ask: value = object["say"] as? String ?? ""
            case .draft: value = object["text"] as? String ?? ""
            case .open: value = object["url"] as? String ?? ""
            case .done, .later: value = ""
            }
            let needsValue = does == .ask || does == .draft || does == .open
            // Done and Later draw the app's own words, so they need no label.
            guard !label.isEmpty || !needsValue,
                  !needsValue || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            // The links a chat card's open button may open (web pages,
            // Maps, Phone, Messages, Mail, Calendar, Reminders), as the
            // plugin's pick check allows.
            if does == .open {
                guard RichCardSchema.isOpenable(value), URL(string: value) != nil else { return nil }
            }
            self.label = label
            self.does = does
            self.value = value
        }

        /// The link an open action opens.
        var url: URL? { does == .open ? URL(string: value) : nil }
    }

    let body: Body
    let line: String
    let detail: String
    /// At most two, one each of what they do.
    let actions: [Action]
    /// A calendar entry's card with no named step (notifier 0.226.0): a
    /// reminder, so no Do it, only Done and Not now (Eric, 2026-12-03).
    let reminder: Bool

    /// Nil for no look, or a shape this build doesn't know with nothing to
    /// draw: the card shows its words.
    /// The plugin's dates are Gregorian whatever calendar the phone uses
    /// (as PhoneSync reads them), in the phone's time zone.
    static var wireCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    init?(json: Any?, calendar: Calendar = PulseLook.wireCalendar) {
        guard let object = json as? [String: Any], let shape = object["shape"] as? String else { return nil }
        let facts = object["facts"] as? [String: Any] ?? [:]
        line = object["line"] as? String ?? ""
        detail = object["detail"] as? String ?? ""
        var actions: [Action] = []
        for raw in object["actions"] as? [Any] ?? [] where actions.count < 2 {
            if let action = Action(json: raw), !actions.contains(where: { $0.does == action.does }) {
                actions.append(action)
            }
        }
        self.actions = actions
        reminder = object["reminder"] as? Bool ?? false
        body = Self.body(shape, facts, calendar: calendar) ?? .plain
    }

    private static func body(_ shape: String, _ facts: [String: Any], calendar: Calendar) -> Body? {
        let text = { (key: String) in (facts[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        switch shape {
        case "date":
            guard let found = Self.day(text("day"), calendar: calendar) else { return nil }
            return .date(day: found.date, what: text("what"), whose: text("whose"))
        case "due":
            guard let found = Self.day(text("due"), calendar: calendar) else { return nil }
            return .due(due: found.date, hasTime: found.hasTime,
                        noticed: Self.day(text("noticed"), calendar: calendar)?.date)
        case "runs":
            let rawResults = facts["results"] as? [Any] ?? []
            let results = rawResults.compactMap { $0 as? String }
            guard !results.isEmpty, results.count == rawResults.count, results.allSatisfy({ $0 == "ok" || $0 == "fail" }) else { return nil }
            return .runs(job: text("job"), results: results.suffix(10).map { $0 == "ok" })
        case "promise":
            guard !text("said").isEmpty else { return nil }
            return .promise(said: text("said"), person: text("person"), place: text("where"), when: text("when"))
        case "status":
            guard !text("label").isEmpty, let state = State(rawValue: text("state")) else { return nil }
            return .status(label: text("label"), state: state)
        case "steps":
            // Every name kept in place: "at" counts the plugin's list as sent.
            let raw = facts["names"] as? [Any] ?? []
            let names = raw.compactMap { $0 as? String }
            guard names.count == raw.count, !names.contains(where: \.isEmpty), names.count >= 2, let at = PulseJSON.int(facts["at"]), names.indices.contains(at) else { return nil }
            return .steps(names: names, at: at)
        case "number":
            guard !text("label").isEmpty, let value = PulseJSON.double(facts["value"]), value.isFinite else { return nil }
            let finite = { (key: String) in PulseJSON.double(facts[key]).flatMap { $0.isFinite ? $0 : nil } }
            return .number(label: text("label"), value: value, unit: text("unit"), was: finite("was"),
                           limit: finite("limit"), better: Better(rawValue: text("better")))
        case "waiting":
            guard !text("person").isEmpty, !text("what").isEmpty else { return nil }
            return .waiting(person: text("person"), what: text("what"),
                            since: Self.day(text("since"), calendar: calendar)?.date)
        case "found":
            guard !text("asked").isEmpty, !text("answer").isEmpty, !text("where").isEmpty else { return nil }
            return .found(asked: text("asked"), answer: text("answer"), place: text("where"))
        case "drawn":
            guard let body = facts["body"], let card = RichCard.cards(raw: [body]).first else { return nil }
            return .drawn(card)
        case "prep":
            let lines = (facts["lines"] as? [Any] ?? []).compactMap(PulsePrepLine.init(json:))
            return lines.isEmpty ? nil : .prep(lines: lines)
        case "brief":
            let counts = facts["counts"] as? [String: Any] ?? [:]
            let marks = facts["line_marks"] as? [String: Any] ?? [:]
            return .brief(summary: text("summary"),
                          today: PulseBriefLine.lines(facts["today"], items: facts["today_items"], marks: marks),
                          open: PulseBriefLine.lines(facts["open"], items: facts["open_items"], marks: marks),
                          held: max(0, PulseJSON.int(counts["held"]) ?? 0))
        default:
            return nil
        }
    }

    /// "2026-11-20" (the start of that day) or "2026-11-20T15:00", in the
    /// phone's time zone, which is the user's.
    /// The last moment of `date`'s day, by which a due with no time is due.
    /// A day with no time said in whole days ("today", "tomorrow", "in 3
    /// days"), so a date due today never reads "8 hours ago".
    static func relativeDay(_ day: Date, now: Date = Date(), calendar: Calendar = PulseLook.wireCalendar) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                           to: calendar.startOfDay(for: day)).day ?? 0
        return relativeString(from: DateComponents(day: days))
    }

    /// Formats a named relative date ("tomorrow", "2 hours ago") in the
    /// formatting locale under the cache lock so the underlying
    /// `RelativeDateTimeFormatter` is never accessed concurrently outside it.
    static func relativeString(for date: Date, relativeTo referenceDate: Date) -> String {
        relativeFormatters.localizedString(for: date, relativeTo: referenceDate, locale: AppLocalization.formattingLocale)
    }

    static func relativeString(from dateComponents: DateComponents) -> String {
        relativeFormatters.localizedString(from: dateComponents, locale: AppLocalization.formattingLocale)
    }

    private static let relativeFormatters = RelativeFormatterCache()

    static func endOfDay(_ date: Date, calendar: Calendar = PulseLook.wireCalendar) -> Date {
        let start = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: start)?.addingTimeInterval(-1) ?? date
    }

    static func day(_ value: String, calendar: Calendar = PulseLook.wireCalendar) -> (date: Date, hasTime: Bool)? {
        let parts = value.split(separator: "T", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        // Every part a number: a junk part reads as no date, never a shifted one.
        let dayParts = parts.first?.split(separator: "-", omittingEmptySubsequences: false) ?? []
        let day = dayParts.compactMap { Int($0) }
        guard dayParts.count == 3, day.count == 3 else { return nil }
        var components = DateComponents(year: day[0], month: day[1], day: day[2])
        var hasTime = false
        if parts.count == 2 {
            let clockParts = parts[1].split(separator: ":", omittingEmptySubsequences: false)
            let clock = clockParts.compactMap { Int($0) }
            guard clockParts.count == 2, clock.count == 2, (0..<24).contains(clock[0]), (0..<60).contains(clock[1]) else { return nil }
            components.hour = clock[0]
            components.minute = clock[1]
            hasTime = true
        }
        guard components.isValidDate(in: calendar), let date = calendar.date(from: components) else { return nil }
        return (date, hasTime)
    }

    /// Something to draw beyond the words.
    var drawsBody: Bool {
        if case .plain = body { return false }
        return true
    }

    /// The ask action, which takes the place of Do it.
    var ask: Action? { actions.first { $0.does == .ask } }

    /// The actions drawn as their own buttons: done and later are the
    /// card's own Done and Not now, and ask is Do it.
    var extraActions: [Action] { actions.filter { $0.does == .open || $0.does == .draft } }

    var offersLater: Bool { actions.contains { $0.does == .later } }

    /// Brief: the summary as the brief's first line.
    var briefParts: (summary: String, today: [PulseBriefLine], open: [PulseBriefLine], held: Int)? {
        if case let .brief(summary, today, open, held) = body { return (summary, today, open, held) }
        return nil
    }
}

extension PulseCard {
    /// Its look quotes what was promised, so the card's own quote would
    /// say it twice.
    var drawsPromise: Bool {
        if case .promise = look?.body { return true }
        return false
    }
}

/// The last relative formatter made, kept while the locale stays. Formatting
/// happens inside `lock` so the mutable `RelativeDateTimeFormatter` never
/// escapes across threads.
private final class RelativeFormatterCache: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: RelativeDateTimeFormatter?

    func localizedString(for date: Date, relativeTo referenceDate: Date, locale: Locale) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatterLocked(for: locale).localizedString(for: date, relativeTo: referenceDate)
    }

    func localizedString(from dateComponents: DateComponents, locale: Locale) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatterLocked(for: locale).localizedString(from: dateComponents)
    }

    private func formatterLocked(for locale: Locale) -> RelativeDateTimeFormatter {
        if let kept, kept.locale == locale { return kept }
        let made = RelativeDateTimeFormatter()
        made.dateTimeStyle = .named
        made.locale = locale
        kept = made
        return made
    }
}

/// One line of the morning brief (pulse_brief.look): its words and, when it
/// is about one remembered item (plugin 0.253.0), that item, which the line
/// offers Done and Not now on (`POST /pulse/brief_line`), and how it stands.
struct PulseBriefLine: Equatable {
    enum Mark: Equatable {
        /// Done on this line (`byUser`, which Undo takes back), or the item
        /// got done elsewhere (a chat, its card).
        case done(byUser: Bool)
        /// Not now: out of the brief and the report for a week.
        case rest
    }

    let text: String
    let item: Int?
    var mark: Mark?

    static func lines(_ texts: Any?, items: Any?, marks: [String: Any]) -> [PulseBriefLine] {
        let ids = items as? [Any] ?? []
        // Paired by position before a line that isn't text is skipped, so
        // no line takes another's item.
        return (texts as? [Any] ?? []).enumerated().compactMap { index, raw in
            guard let text = raw as? String else { return nil }
            let item = index < ids.count ? PulseJSON.int(ids[index]) : nil
            return PulseBriefLine(text: text, item: item, mark: item.flatMap { parsedMark(marks[String($0)]) })
        }
    }

    private static func parsedMark(_ value: Any?) -> Mark? {
        guard let value = value as? [String: Any] else { return nil }
        switch value["what"] as? String {
        case "done": return .done(byUser: (value["by"] as? String) == "user")
        case "rest": return .rest
        default: return nil
        }
    }
}
