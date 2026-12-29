//
//  PhoneContactDates.swift
//  Conduit
//
//  The dates on a picked person's card beside their birthday: a birthday in
//  another calendar (Chinese, Hebrew and the rest iOS knows) and an
//  anniversary. Conduit reads them for the picked people only, shows each
//  with the day it next falls on, and sends one only once the user turned it
//  on for that person. The days are worked out here, so the host converts no
//  calendar.
//

import Foundation

struct PhoneContactDate: Codable, Hashable, Identifiable {
    enum Kind: String, Codable {
        case birthday, anniversary
    }

    var id: Self { self }

    var kind: Kind
    /// Apple's identifier for the calendar it's in: `gregorian`, `chinese`.
    var calendar: String
    /// The month and day in that calendar.
    var month: Int
    var day: Int
    /// In the leap month of that number (Chinese calendars).
    var leap: Bool?
    /// The year a Gregorian anniversary began. Another calendar's year
    /// would only be counted wrong against a Gregorian one, so it isn't kept.
    var year: Int?

    /// How many days ahead go to the host: five years, should the phone not
    /// sync for a while.
    static let daysSent = 5
    /// The most anniversaries read from one card. With the birthday, the
    /// five dates the host takes.
    static let maximumAnniversaries = 4

    /// Nil for a date in a calendar this build can't name or without its
    /// month and day, and for a Gregorian birthday, which is the card's own.
    init?(kind: Kind, parts: DateComponents) {
        // Contacts gives a birthday's calendar; an anniversary with none is
        // an ordinary date.
        guard let calendar = parts.calendar.map({ Self.name(of: $0.identifier) })
                ?? (kind == .anniversary ? "gregorian" : nil),
              kind == .anniversary || calendar != "gregorian",
              let month = parts.month, let day = parts.day,
              (1...13).contains(month), (1...32).contains(day) else { return nil }
        self.kind = kind
        self.calendar = calendar
        self.month = month
        self.day = day
        if parts.isLeapMonth == true { leap = true }
        if calendar == "gregorian" {
            // 29 February is a real date without its year.
            guard month <= 12, day <= [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1] else { return nil }
            // A year before this is a placeholder (Contacts' own is 1604).
            if let year = parts.year, (1900...9999).contains(year) { self.year = year }
        }
    }

    // MARK: The days it falls on

    /// The next days it falls on, today in `timeZone` included, soonest
    /// first, each as midnight GMT. `daysBack` starts that much earlier.
    ///
    /// Worked out a calendar year at a time, not with `nextDate(after:)`,
    /// which passes over a year without the month or the day: a birthday in
    /// a leap month falls in the plain one in other years (Hebrew Adar I in
    /// Adar), and the 30th of a 29-day month on the 29th, as 29 February
    /// does on the 28th. The Hebrew custom is the first of the next month.
    /// Hebrew months keep their numbers in every year: Adar (Adar II) is 7
    /// and Elul 13, and a year of twelve has no 6.
    func days(after now: Date = Date(), in timeZone: TimeZone = .current, daysBack: Int = 0, count: Int = daysSent) -> [Date] {
        guard let identifier = Self.identifier(of: calendar) else { return [] }
        // A date on a card has no time zone: every day is GMT's, and only
        // which day today is comes from the phone's zone.
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        guard let today = Self.gregorian.date(from: local.dateComponents([.year, .month, .day], from: now)),
              let first = Self.gregorian.date(byAdding: .day, value: -daysBack, to: today) else { return [] }
        var own = Calendar(identifier: identifier)
        own.timeZone = Self.gmt
        var found: [Date] = []
        var cursor = first
        // A year more than asked for: this year's may have passed.
        for _ in 0...count where found.count < count {
            guard let year = own.dateInterval(of: .year, for: cursor) else { break }
            if let day = day(in: year, of: own), day >= first { found.append(day) }
            cursor = year.end
        }
        return found
    }

    private func day(in year: DateInterval, of own: Calendar) -> Date? {
        var plain: DateInterval?
        var chosen: DateInterval?
        var after: DateInterval?
        var cursor = year.start
        while cursor < year.end, let span = own.dateInterval(of: .month, for: cursor), span.end > cursor {
            let parts = own.dateComponents([.month], from: span.start)
            if parts.month == month {
                if (parts.isLeapMonth ?? false) == (leap ?? false) { chosen = span } else { plain = plain ?? span }
            } else if let number = parts.month, number > month, after == nil {
                after = span
            }
            cursor = span.end
        }
        // `after`: the month a year without this one goes on to (Adar, for
        // Adar I).
        guard let span = chosen ?? plain ?? after else { return nil }
        let length = Int((span.duration / 86_400).rounded())
        let offset = calendar == "hebrew" ? day - 1 : min(day, length) - 1
        return Self.gregorian.date(byAdding: .day, value: offset, to: span.start)
    }

    /// As the host takes it; nil when its days can't be worked out.
    func json(now: Date = Date(), timeZone: TimeZone = .current) -> [String: Any]? {
        var value: [String: Any] = ["kind": kind.rawValue, "calendar": calendar, "month": month, "day": day]
        if calendar == "gregorian" {
            if let year { value["year"] = year }
            return value
        }
        // From two days back: a host far west of this phone (UTC-11 against
        // UTC+14) may still be on that day.
        let days = days(after: now, in: timeZone, daysBack: 2)
        guard !days.isEmpty else { return nil }
        if leap == true { value["leap"] = true }
        value["occurrences"] = days.map(Self.text)
        return value
    }

    static let gmt = TimeZone(secondsFromGMT: 0) ?? .current
    private static let gregorian: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = gmt
        return calendar
    }()

    private static func text(_ day: Date) -> String {
        let parts = gregorian.dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: Calendars

    /// The calendars by the names the host takes. One missing here is never
    /// read as another: its date is left out.
    private static let calendars: [(name: String, identifier: Calendar.Identifier)] = {
        var known: [(name: String, identifier: Calendar.Identifier)] = [
            ("gregorian", .gregorian), ("buddhist", .buddhist), ("chinese", .chinese), ("coptic", .coptic),
            ("ethiopic", .ethiopicAmeteMihret), ("ethiopic-amete-alem", .ethiopicAmeteAlem), ("hebrew", .hebrew),
            ("indian", .indian), ("islamic", .islamic), ("islamic-civil", .islamicCivil),
            ("islamic-tbla", .islamicTabular), ("islamic-umalqura", .islamicUmmAlQura), ("japanese", .japanese),
            ("persian", .persian), ("roc", .republicOfChina),
        ]
        if #available(iOS 26, *) {
            known += [("dangi", .dangi), ("vietnamese", .vietnamese)]
        }
        return known
    }()

    static func name(of identifier: Calendar.Identifier) -> String? {
        identifier == .iso8601 ? "gregorian" : calendars.first { $0.identifier == identifier }?.name
    }

    static func identifier(of name: String) -> Calendar.Identifier? {
        calendars.first { $0.name == name }?.identifier
    }
}

extension PhonePerson {
    func shares(_ date: PhoneContactDate) -> Bool {
        sharedDates?.contains(date) == true
    }

    /// The user's yes or no to one date on their card.
    mutating func share(_ date: PhoneContactDate, _ on: Bool) {
        let kept = (otherDates ?? []).filter { $0 == date ? on : shares($0) }
        sharedDates = kept.isEmpty ? nil : kept
    }

    /// What the user typed or chose for `earlier`, the same person read
    /// before. A yes is for the date that was shown: one added or changed on
    /// the card starts off, and one that left it takes its yes along. A read
    /// that left the dates out changes nothing.
    mutating func keepChoices(of earlier: PhonePerson) {
        relation = earlier.relation
        if otherDates == nil { otherDates = earlier.otherDates }
        let kept = (otherDates ?? []).filter(earlier.shares)
        sharedDates = kept.isEmpty ? nil : kept
    }

    /// The dates to offer a switch for: all of them when the plugin takes
    /// them, else only one left on, so it can be turned off.
    func offeredDates(pluginTakesThem: Bool) -> [PhoneContactDate] {
        (otherDates ?? []).filter { pluginTakesThem || shares($0) }
    }

    /// The dates the user turned on, as the host takes them.
    func sharedDatesJSON(now: Date = Date(), timeZone: TimeZone = .current) -> [[String: Any]] {
        (otherDates ?? []).filter(shares).compactMap { $0.json(now: now, timeZone: timeZone) }
    }
}
