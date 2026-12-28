import CoreLocation
import EventKit
import Foundation

/// Reads what a guest let a bot see (stage 6): only the days asked for, and only titles, times and
/// places. No notes, guests, links, calendar names or ids, and nothing is ever written. Apart from the
/// owner's phone sharing (EventKitPhoneSource), whose choices are for their own Hermes.
@MainActor
final class GuestPhoneReader: GuestPhoneReading {
    /// The plugin's PHONE_MAX_ROWS and PHONE_MAX_WORDS.
    nonisolated static let maxRows = 100
    nonisolated static let maxWords = 200
    /// About how exact a position is sent, in meters.
    nonisolated static let accuracy = 100

    private lazy var events = GuestEventStore()
    private lazy var location = LocationFixProvider()

    func isAllowed(_ kind: GuestPhoneKind) -> Bool {
        switch kind {
        case .calendar: return EKEventStore.authorizationStatus(for: .event) == .fullAccess
        case .reminders: return EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        case .location: return location.canLocate
        }
    }

    func requestAccess(_ kind: GuestPhoneKind) async -> Bool {
        if isAllowed(kind) { return true }
        switch kind {
        case .calendar: return await events.requestEvents()
        case .reminders: return await events.requestReminders()
        case .location:
            _ = await location.requestWhenInUse()
            return location.canLocate
        }
    }

    func read(_ ask: GuestPhoneAsk) async -> GuestJSON? {
        switch ask.kind {
        case .calendar:
            guard let first = ask.from.flatMap(GuestPhoneDays.start), let last = ask.to.flatMap(GuestPhoneDays.start),
                  let end = GuestPhoneDays.after(last), first < end else { return nil }
            return await events.calendar(from: first, to: end)
        case .reminders:
            var end: Date?
            if let to = ask.to {
                guard let last = GuestPhoneDays.start(to), let after = GuestPhoneDays.after(last) else { return nil }
                end = after
            }
            return await events.reminders(dueBefore: end)
        case .location:
            guard let fix = await location.currentFix(accuracy: kCLLocationAccuracyHundredMeters, maxAge: 120) else { return nil }
            return Self.json(fix)
        }
    }

    /// A position to about 100 meters: three decimals of a degree.
    nonisolated static func json(_ fix: CLLocation) -> GuestJSON {
        func rounded(_ degrees: Double) -> Double { (degrees * 1000).rounded() / 1000 }
        return .obj(["location": .obj([
            "lat": .double(rounded(fix.coordinate.latitude)), "lon": .double(rounded(fix.coordinate.longitude)),
            "accuracy_m": .int(max(accuracy, Int(min(max(fix.horizontalAccuracy, 0), 1_000_000).rounded(.up)))),
            "at": .int(max(0, Int(fix.timestamp.timeIntervalSince1970))),
        ])])
    }

    nonisolated static func words(_ text: String?) -> String {
        String(String.UnicodeScalarView((text ?? "").unicodeScalars.prefix(maxWords)))
    }
}

/// The wire's days and wall clock times: Gregorian and where this device is, whatever its own calendar.
enum GuestPhoneDays {
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    /// `2026-12-27`'s first moment here.
    static func start(_ day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard day.count == 10, parts.count == 3,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              text(date, time: false) == day else { return nil }
        return calendar.startOfDay(for: date)
    }

    static func after(_ day: Date) -> Date? { calendar.date(byAdding: .day, value: 1, to: day).map(calendar.startOfDay) }

    static func text(_ date: Date, time: Bool) -> String {
        text(calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date), time: time)
    }

    static func text(_ parts: DateComponents, time: Bool) -> String {
        let day = String(format: "%04d-%02d-%02d", locale: Locale(identifier: "en_US_POSIX"), parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        guard time else { return day }
        return day + String(format: "T%02d:%02d", locale: Locale(identifier: "en_US_POSIX"), parts.hour ?? 0, parts.minute ?? 0)
    }
}

/// EventKit off the main thread. Its objects never leave here: only the answer's JSON does.
private final class GuestEventStore: @unchecked Sendable {
    private let store = EKEventStore()

    func requestEvents() async -> Bool { (try? await store.requestFullAccessToEvents()) ?? false }
    func requestReminders() async -> Bool { (try? await store.requestFullAccessToReminders()) ?? false }

    func calendar(from start: Date, to end: Date) async -> GuestJSON {
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let found = store.events(matching: predicate)
            .filter { $0.status != .canceled && $0.startDate != nil && $0.endDate != nil }
            .sorted { $0.startDate < $1.startDate }
        let rows = found.prefix(GuestPhoneReader.maxRows).map { event -> GuestJSON in
            var row: [GuestJSON.Member] = [
                .init("title", .string(GuestPhoneReader.words(event.title))),
                .init("start", .string(GuestPhoneDays.text(event.startDate, time: !event.isAllDay))),
                .init("end", .string(GuestPhoneDays.text(event.endDate, time: !event.isAllDay))),
                .init("all_day", .bool(event.isAllDay)),
            ]
            if let place = event.location, !place.isEmpty { row.append(.init("place", .string(GuestPhoneReader.words(place)))) }
            return .object(row)
        }
        return Self.answer("events", rows, more: found.count > rows.count)
    }

    /// Open reminders, the soonest due first and those with no date last.
    /// Nil when EventKit couldn't say, which isn't the same as none.
    func reminders(dueBefore end: Date?) async -> GuestJSON? {
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: end, calendars: nil)
        return await withCheckedContinuation { continuation in
            let once = GuestResumeOnce()
            store.fetchReminders(matching: predicate) { found in
                // Read here: EventKit's objects stay on its own thread. It may call this again.
                guard once.claim() else { return }
                guard let found else { return continuation.resume(returning: nil) }
                let all = found.map { reminder -> (due: String?, title: String) in
                    let due = reminder.dueDateComponents.map { parts -> String in
                        // A due time kept in another zone is said in this one.
                        if parts.hour != nil, parts.timeZone != nil, let date = GuestPhoneDays.calendar.date(from: parts) {
                            return GuestPhoneDays.text(date, time: true)
                        }
                        return GuestPhoneDays.text(parts, time: parts.hour != nil)
                    }
                    return (due, GuestPhoneReader.words(reminder.title))
                }
                .sorted { ($0.due ?? "~", $0.title) < ($1.due ?? "~", $1.title) }
                let rows = all.prefix(GuestPhoneReader.maxRows).map { item -> GuestJSON in
                    var row: [GuestJSON.Member] = [.init("title", .string(item.title))]
                    if let due = item.due { row.append(.init("due", .string(due))) }
                    return .object(row)
                }
                continuation.resume(returning: Self.answer("reminders", rows, more: all.count > rows.count))
            }
        }
    }

    private static func answer(_ key: String, _ rows: [GuestJSON], more: Bool) -> GuestJSON {
        .object([.init(key, .array(rows)), .init("more", .bool(more)), .init("zone", .string(TimeZone.current.identifier))])
    }
}

private final class GuestResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
}
