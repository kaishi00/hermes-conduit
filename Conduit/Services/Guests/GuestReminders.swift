//  GuestReminders.swift
//  Conduit
//
//  Guest access stage 5: the guest's own reminders. The owner's plugin keeps
//  them and sends a row per reminder; creating and changing them is done by
//  asking the bot, so this only decodes, lists, pauses, resumes and deletes.

import Foundation

/// What a `guest.reminders` request asked for.
enum GuestRemindersAction: String, Equatable, Sendable {
    case list
    case pause
    case resume
    case delete
}

/// One of the guest's own reminders (a Row of `guest.reminders`).
struct GuestReminderRow: Equatable, Identifiable, Sendable {
    /// How it arrives: a notification, or both a notification and a chat message.
    enum How: Equatable, Sendable {
        case notification
        case message
        /// Rings with Answer and Decline, then reads it aloud.
        case call
        case other(String)
    }

    /// How a repeating reminder repeats.
    struct Repeat: Equatable, Sendable {
        enum Unit: Equatable, Sendable {
            case hour
            case day
            case week
            case month
            case year
            case other(String)
        }

        let unit: Unit
        let interval: Int
        /// Weekday numbers, 0 = Monday. Only for `.week`.
        let days: [Int]?
    }

    let id: String
    let bot: String
    let text: String
    let how: How
    /// Epoch seconds; nil while paused.
    let at: Date?
    /// The IANA zone the wall clock is in.
    let zone: String
    /// The wall clock start in `zone` (`2026-12-26T17:00`).
    let start: String
    let repeatRule: Repeat?
    let paused: Bool

    init(id: String, bot: String, text: String, how: How, at: Date?, zone: String, start: String,
         repeatRule: Repeat?, paused: Bool) {
        self.id = id
        self.bot = bot
        self.text = text
        self.how = how
        self.at = at
        self.zone = zone
        self.start = start
        self.repeatRule = repeatRule
        self.paused = paused
    }

    /// A row of a `guest.reminders` list. A malformed row is nil and dropped;
    /// an unknown `how` or repeat `unit` from a newer owner is kept.
    init?(json row: GuestJSON) {
        guard let id = row["id"]?.string, GuestReminders.isReminderID(id),
              let bot = row["bot"]?.string, !bot.isEmpty,
              let text = row["text"]?.string,
              let howText = row["how"]?.string,
              let atJSON = row["at"],
              let zone = row["zone"]?.string, !zone.isEmpty,
              let start = row["start"]?.string, !start.isEmpty,
              let paused = row["paused"]?.bool else { return nil }
        let at: Date?
        switch atJSON {
        case .null:
            at = nil
        case .integer(let seconds):
            at = Date(timeIntervalSince1970: TimeInterval(seconds))
        case .double(let seconds):
            at = Date(timeIntervalSince1970: seconds)
        default:
            return nil
        }
        let repeatRule: Repeat?
        if let repeatJSON = row["repeat"] {
            switch repeatJSON {
            case .null:
                repeatRule = nil
            default:
                guard let repeatRuleJSON = Repeat(json: repeatJSON) else { return nil }
                repeatRule = repeatRuleJSON
            }
        } else {
            repeatRule = nil
        }
        let how: How
        switch howText {
        case "notification": how = .notification
        case "message": how = .message
        case "call": how = .call
        default: how = .other(howText)
        }
        self.init(id: id, bot: bot, text: text, how: how, at: at, zone: zone, start: start,
                  repeatRule: repeatRule, paused: paused)
    }
}

extension GuestReminderRow.Repeat {
    init?(json value: GuestJSON) {
        guard let unitText = value["unit"]?.string, let interval = value["interval"]?.int,
              (1...99).contains(interval) else { return nil }
        let unit: Unit
        switch unitText {
        case "hour": unit = .hour
        case "day": unit = .day
        case "week": unit = .week
        case "month": unit = .month
        case "year": unit = .year
        default: unit = .other(unitText)
        }
        var days: [Int]?
        if unit == .week, let daysJSON = value["days"] {
            switch daysJSON {
            case .null:
                days = nil
            case .array(let values):
                var parsed: [Int] = []
                for item in values {
                    guard let day = item.int, (0...6).contains(day) else { return nil }
                    if !parsed.contains(day) { parsed.append(day) }
                }
                days = parsed.sorted()
            default:
                return nil
            }
        }
        self.init(unit: unit, interval: interval, days: days)
    }
}

/// The owner's own scheduled job of that bot, read only, only for a Shared guest.
struct GuestReminderJob: Equatable, Sendable {
    let bot: String
    let name: String
    let at: Date?
    let paused: Bool

    init?(json row: GuestJSON) {
        guard let bot = row["bot"]?.string, !bot.isEmpty,
              let name = row["name"]?.string, !name.isEmpty,
              let atJSON = row["at"],
              let paused = row["paused"]?.bool else { return nil }
        let at: Date?
        switch atJSON {
        case .null:
            at = nil
        case .integer(let seconds):
            at = Date(timeIntervalSince1970: TimeInterval(seconds))
        case .double(let seconds):
            at = Date(timeIntervalSince1970: seconds)
        default:
            return nil
        }
        self.init(bot: bot, name: name, at: at, paused: paused)
    }

    init(bot: String, name: String, at: Date?, paused: Bool) {
        self.bot = bot
        self.name = name
        self.at = at
        self.paused = paused
    }
}

/// The whole list every `guest.reminders` success answers with.
struct GuestRemindersList: Equatable, Sendable {
    let reminders: [GuestReminderRow]
    let others: [GuestReminderJob]

    /// Decodes a reply's data. Missing or malformed `reminders` is an error,
    /// never an empty list; a malformed single row is dropped.
    static func decode(_ data: GuestJSON) throws -> GuestRemindersList {
        guard let rows = data["reminders"]?.array else { throw GuestRequestError(code: "unavailable") }
        let reminders = rows.compactMap(GuestReminderRow.init(json:))
        let others: [GuestReminderJob]
        if let otherData = data["others"] {
            switch otherData {
            case .null:
                others = []
            case .array(let values):
                others = values.compactMap(GuestReminderJob.init(json:))
            default:
                throw GuestRequestError(code: "unavailable")
            }
        } else {
            others = []
        }
        return GuestRemindersList(reminders: reminders, others: others)
    }
}

/// An unsolicited `guest.reminder` that came round: kept on the guest's saved
/// record until dismissed so it survives a relaunch.
struct GuestArrivedReminder: Codable, Equatable, Identifiable, Sendable {
    /// `<reminder>.<due>`, the envelope's own id, for dedupe across relaunch.
    let id: String
    let bot: String
    let text: String
    let due: Date
    let chat: String?

    init(id: String, bot: String, text: String, due: Date, chat: String?) {
        self.id = id
        self.bot = bot
        self.text = text
        self.due = due
        self.chat = chat
    }
}

/// The reminders screen's pure decode, display and refusal words.
enum GuestReminders {
    static let maxArrived = 20
    static let maxSeen = 50

    /// One time a reminder came round, `<reminder>.<due>`.
    static func isRingID(_ id: String) -> Bool {
        id.range(of: "^[0-9a-f]{16}\\.[0-9]{1,12}$", options: .regularExpression) != nil
    }

    static func isReminderID(_ id: String) -> Bool {
        id.count == 16 && id.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// The instant a row shows: `at` when running, else its wall clock `start` in its own zone.
    static func date(for row: GuestReminderRow) -> Date? {
        if let at = row.at { return at }
        return startDate(row.start, zone: row.zone)
    }

    /// When a row comes round, as it reads on screen. A paused one that repeats shows only its time of
    /// day: its first date is long past, and its next isn't known until it's resumed.
    static func whenText(for row: GuestReminderRow, now: Date = Date(), locale: Locale = AppLocalization.formattingLocale,
                         calendar: Calendar = .current, language: AppLanguage? = nil) -> String? {
        guard let date = date(for: row) else { return nil }
        if row.at == nil, let rule = row.repeatRule {
            return rule.unit == .hour ? nil : clockText(for: date, locale: locale, calendar: calendar)
        }
        return timeText(for: date, now: now, locale: locale, calendar: calendar, language: language)
    }

    private static func clockText(for date: Date, locale: Locale, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func startDate(_ start: String, zone: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: zone) ?? .current
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return formatter.date(from: start)
    }

    /// The soonest running reminder, or nil when none is coming up.
    static func next(_ reminders: [GuestReminderRow]) -> GuestReminderRow? {
        reminders.filter { !$0.paused && $0.at != nil }
            .sorted { ($0.at ?? .distantFuture) < ($1.at ?? .distantFuture) }
            .first
    }

    /// "Today, 5:00 PM", "Tomorrow, 5:00 PM", else "Wed, Dec 30, 5:00 PM":
    /// the instant in the reader's locale and calendar.
    static func timeText(for date: Date, now: Date = Date(), locale: Locale = AppLocalization.formattingLocale,
                         calendar: Calendar = .current, language: AppLanguage? = nil) -> String {
        let time = clockText(for: date, locale: locale, calendar: calendar)
        let today = calendar.startOfDay(for: now)
        let day = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: today, to: day).day ?? 0
        if days == 0 {
            return String(format: AppLocalization.string("Today, %@", table: .rooms, language: language), time)
        }
        if days == 1 {
            return String(format: AppLocalization.string("Tomorrow, %@", table: .rooms, language: language), time)
        }
        let dateFormatter = DateFormatter()
        dateFormatter.locale = locale
        dateFormatter.calendar = calendar
        dateFormatter.timeZone = calendar.timeZone
        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        dateFormatter.setLocalizedDateFormatFromTemplate(sameYear ? "EEEMMMd" : "EEEMMMdyyyy")
        let dayText = dateFormatter.string(from: date)
        return String(format: AppLocalization.string("%1$@, %2$@", table: .rooms, language: language), dayText, time)
    }

    /// "Every weekday", "Every 2 weeks on Tue, Fri", "Every day"; nil for no repeat.
    static func repeatText(_ repeatRule: GuestReminderRow.Repeat, locale: Locale = AppLocalization.formattingLocale,
                           language: AppLanguage? = nil) -> String? {
        let interval = repeatRule.interval
        // Interpolated, not a format string, so each language picks its plural.
        let everyCount = interval
        switch repeatRule.unit {
        case .hour:
            if interval == 1 { return AppLocalization.string("Every hour", language: language) }
            return AppLocalization.string("Every \(everyCount) hours", language: language)
        case .day:
            if interval == 1 { return AppLocalization.string("Every day", language: language) }
            return AppLocalization.string("Every \(everyCount) days", language: language)
        case .week:
            let days = repeatRule.days ?? []
            if interval == 1, days.count == 5, Set(days) == Set(0...4) {
                return AppLocalization.string("Every weekday", table: .rooms, language: language)
            }
            if days.isEmpty {
                if interval == 1 { return AppLocalization.string("Every week", table: .rooms, language: language) }
                return AppLocalization.string("Every \(everyCount) weeks", table: .rooms, language: language)
            }
            let names = weekdayNames(days, locale: locale)
            if interval == 1 {
                return String(format: AppLocalization.string("Every week on %@", table: .rooms, language: language), names)
            }
            let every = AppLocalization.string("Every \(everyCount) weeks", table: .rooms, language: language)
            return String(format: AppLocalization.string("%1$@ on %2$@", table: .rooms, language: language), every, names)
        case .month:
            if interval == 1 { return AppLocalization.string("Every month", table: .rooms, language: language) }
            return AppLocalization.string("Every \(everyCount) months", table: .rooms, language: language)
        case .year:
            if interval == 1 { return AppLocalization.string("Every year", table: .rooms, language: language) }
            return AppLocalization.string("Every \(everyCount) years", table: .rooms, language: language)
        case .other:
            return AppLocalization.string("Repeats", language: language)
        }
    }

    /// The row's repeat. Its days are those of the zone it was set in, and its time reads in this device's:
    /// where the two clocks differ, days carry the zone's name, as Scheduled does ("Every week on Mon (Asia/Tokyo)").
    static func repeatText(for row: GuestReminderRow, locale: Locale = AppLocalization.formattingLocale,
                           calendar: Calendar = .current, language: AppLanguage? = nil) -> String? {
        guard let rule = row.repeatRule, let words = repeatText(rule, locale: locale, language: language) else { return nil }
        guard rule.unit == .week, rule.days?.isEmpty == false,
              let zone = ProfileTimeZone.scheduleZoneLabel(profileSetting: row.zone, device: calendar.timeZone) else { return words }
        return AppLocalization.string("\(words) (\(zone))", language: language)
    }

    private static func weekdayNames(_ days: [Int], locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        let symbols = formatter.shortWeekdaySymbols ?? ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        return days.map { day in symbols[(day + 1) % 7] }.joined(separator: ", ")
    }

    static func howText(_ how: GuestReminderRow.How, language: AppLanguage? = nil) -> String {
        switch how {
        case .notification:
            return AppLocalization.string("Notification", language: language)
        case .message:
            return AppLocalization.string("Notification and message", table: .rooms, language: language)
        case .call:
            return AppLocalization.string("Rings and reads aloud", table: .rooms, language: language)
        case .other:
            return AppLocalization.string("Reminder", language: language)
        }
    }

    static func homeSubtitle(reminders: [GuestReminderRow], now: Date = Date(),
                             locale: Locale = AppLocalization.formattingLocale,
                             calendar: Calendar = .current, botName: String, language: AppLanguage? = nil) -> String {
        if let next = next(reminders), let at = next.at {
            let when = timeText(for: at, now: now, locale: locale, calendar: calendar, language: language)
            return String(format: AppLocalization.string("%1$@ · %2$@", table: .rooms, language: language), next.text, when)
        }
        return String(format: AppLocalization.string("Ask %@ to remind you of something", table: .rooms, language: language), botName)
    }

    /// Why an action was refused, in the guest's words.
    static func refusal(_ code: String, owner: String) -> String {
        switch code {
        case "gone":
            return AppLocalization.string("That reminder is gone.", table: .rooms)
        case "past":
            return AppLocalization.string("That reminder's time has passed.", table: .rooms)
        case "too_large":
            return AppLocalization.string("That reminder is too large to change.", table: .rooms)
        case "not_yours":
            return AppLocalization.string("That reminder isn't yours anymore.", table: .rooms)
        case "revoked":
            return String(format: AppLocalization.string("You no longer have access to reminders from %@.", table: .rooms), owner)
        case "unavailable", "unreachable":
            return String(format: AppLocalization.string("Couldn't reach %@'s Hermes. Check your connection and try again.", table: .rooms), owner)
        default:
            return AppLocalization.string("Couldn't change that reminder. Try again.", table: .rooms)
        }
    }

    /// Why refreshing the list failed; the last list stays shown.
    static func refreshFailure(_ code: String, owner: String) -> String {
        if code == "unavailable" || code == "unreachable" {
            return String(format: AppLocalization.string("Couldn't reach %@'s Hermes. Check your connection and try again.", table: .rooms), owner)
        }
        return AppLocalization.string("Couldn't refresh reminders.", table: .rooms)
    }
}

extension GuestSession {
    /// Changes when a list read earlier no longer says how things are: one came round, the bots
    /// changed, or the owner's plugin takes reminders no longer.
    var remindersKey: String { "\(access.takesReminders):\(grantGeneration):\(access.seenReminderIDs?.last ?? "")" }

    /// What the guest home's next reminder depends on besides: a change made on the list, and a reply
    /// that finished, whose bot may have set one.
    var remindersHomeKey: String {
        "\(remindersKey):\(remindersChanges):\(turnsClosed)"
    }

    /// The whole list. `zone` is read at send time.
    func reminders() async throws -> GuestRemindersList {
        try await reminderRequest(.list, id: nil)
    }

    func pauseReminder(id: String) async throws -> GuestRemindersList {
        try await reminderRequest(.pause, id: id)
    }

    func resumeReminder(id: String) async throws -> GuestRemindersList {
        try await reminderRequest(.resume, id: id)
    }

    func deleteReminder(id: String) async throws -> GuestRemindersList {
        try await reminderRequest(.delete, id: id)
    }

    private func reminderRequest(_ action: GuestRemindersAction, id: String?) async throws -> GuestRemindersList {
        if !access.takesReminders { throw GuestRequestError(code: "unavailable") }
        if action != .list {
            guard let id, GuestReminders.isReminderID(id) else { throw GuestRequestError(code: "unavailable") }
        }
        var fields: [GuestJSON.Member] = [.init("zone", .string(zone()))]
        if onRing != nil { fields.append(.init("rings", .bool(true))) }
        if action != .list { fields.append(.init("do", .string(action.rawValue))) }
        if let id { fields.append(.init("id", .string(id))) }
        let data: GuestJSON
        do {
            data = try await request("guest.reminders", fields)
        } catch let error as GuestRequestError where error.code == "gone" {
            remindersChanges += 1
            throw error
        }
        if action != .list { remindersChanges += 1 }
        return try GuestRemindersList.decode(data)
    }

    /// An unsolicited `guest.reminder`: kept for the guest home unless this id was already seen.
    /// False when it couldn't be saved: the reader then leaves it in the inbox and reads it again.
    func recordReminder(_ body: GuestJSON) -> Bool {
        guard isLive else { return true }
        guard let id = body["id"]?.string, !id.isEmpty,
              let bot = body["bot"]?.string, !bot.isEmpty,
              let text = body["text"]?.string,
              let dueJSON = body["due"], let due = Self.epoch(dueJSON),
              // One of a bot that's no longer shared came round too late.
              access.bots.contains(where: { $0.id == bot }) else { return true }
        let chat = body["chat"]?.string
        let seen = access.seenReminderIDs ?? []
        guard !seen.contains(id) else { return true }
        let saved = update { access in
            var seen = access.seenReminderIDs ?? []
            guard !seen.contains(id) else { return }
            seen.append(id)
            if seen.count > GuestReminders.maxSeen { seen = Array(seen.suffix(GuestReminders.maxSeen)) }
            access.seenReminderIDs = seen
            var arrived = access.arrivedReminders ?? []
            arrived.removeAll { $0.id == id }
            arrived.insert(GuestArrivedReminder(id: id, bot: bot, text: text, due: due, chat: chat), at: 0)
            access.arrivedReminders = Array(arrived.prefix(GuestReminders.maxArrived))
        }
        if saved, let chat, !chat.isEmpty { reminderChatAt[chat] = now() }
        return saved
    }

    /// Dismisses one arrived card; its id stays seen, so a redelivery never shows it again. One whose card
    /// couldn't be saved yet is seen from now on too.
    /// False when that couldn't be saved, and the card is still there.
    @discardableResult
    func dismissArrivedReminder(id: String) -> Bool {
        guard isLive, !(access.seenReminderIDs ?? []).contains(id)
                || (access.arrivedReminders ?? []).contains(where: { $0.id == id }) else { return true }
        return update { access in
            var seen = access.seenReminderIDs ?? []
            if !seen.contains(id) { seen.append(id) }
            access.seenReminderIDs = Array(seen.suffix(GuestReminders.maxSeen))
            let kept = (access.arrivedReminders ?? []).filter { $0.id != id }
            access.arrivedReminders = kept.isEmpty ? nil : kept
        }
    }

    private static func epoch(_ value: GuestJSON) -> Date? {
        switch value {
        case .integer(let seconds):
            return Date(timeIntervalSince1970: TimeInterval(seconds))
        case .double(let seconds):
            return Date(timeIntervalSince1970: seconds)
        default:
            return nil
        }
    }
}
