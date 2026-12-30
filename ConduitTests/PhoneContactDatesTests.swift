import Contacts
import XCTest
@testable import Conduit

/// The dates on a picked person's card beside the birthday: read, worked out
/// and shared one by one. Every person here is made up.
final class PhoneContactDatesTests: XCTestCase {
    private let gmt = PhoneContactDate.gmt

    private func moment(_ text: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: text))
    }

    /// An anniversary in the Gregorian calendar, a birthday in any other.
    private func date(_ calendar: Calendar.Identifier, _ month: Int, _ day: Int, leap: Bool = false,
                      year: Int? = nil) throws -> PhoneContactDate {
        var parts = DateComponents(calendar: Calendar(identifier: calendar), year: year, month: month, day: day)
        if leap { parts.isLeapMonth = true }
        return try XCTUnwrap(PhoneContactDate(kind: calendar == .gregorian ? .anniversary : .birthday, parts: parts))
    }

    private func next(_ date: PhoneContactDate, after now: String, in zone: TimeZone? = nil, count: Int = 5) throws -> [String] {
        let words = Date.ISO8601FormatStyle(timeZone: gmt).year().month().day()
        return date.days(after: try moment(now), in: zone ?? gmt, count: count).map { $0.formatted(words) }
    }

    // MARK: The days

    func testADateInAnotherCalendarFallsOnItsKnownDays() throws {
        // Lunar New Year and Mid-Autumn.
        XCTAssertEqual(try next(date(.chinese, 1, 1), after: "2026-12-28T12:00:00Z", count: 3),
                       ["2027-02-06", "2028-01-26", "2029-02-13"])
        XCTAssertEqual(try next(date(.chinese, 8, 15), after: "2026-12-28T12:00:00Z", count: 3),
                       ["2027-09-15", "2028-10-03", "2029-09-22"])
        // Hebrew months keep their numbers in years of 13 months (5787) and
        // of 12 (5786, 5788): Nisan 15 is Passover, Elul 29 the eve of Rosh Hashanah.
        XCTAssertEqual(try next(date(.hebrew, 8, 15), after: "2025-12-28T12:00:00Z", count: 3),
                       ["2026-04-02", "2027-04-22", "2028-04-11"])
        XCTAssertEqual(try next(date(.hebrew, 13, 29), after: "2025-12-28T12:00:00Z", count: 3),
                       ["2026-09-11", "2027-10-01", "2028-09-20"])
        // A year of about 354 days comes round twice in 2030.
        XCTAssertEqual(try next(date(.islamicUmmAlQura, 9, 1), after: "2029-12-01T12:00:00Z", count: 2).map { $0.prefix(4) },
                       ["2030", "2030"])
        XCTAssertEqual(try date(.chinese, 1, 1).days().count, PhoneContactDate.daysSent)
    }

    func testAYearWithoutTheMonthOrTheDayStillHasTheDate() throws {
        // Born in the leap 6th month of 2025: the plain 6th month in years without one.
        XCTAssertEqual(try next(date(.chinese, 6, 10, leap: true), after: "2025-01-01T12:00:00Z", count: 2),
                       ["2025-08-03", "2026-07-23"])
        // Born in the plain 6th month: never moved to the leap one.
        XCTAssertEqual(try next(date(.chinese, 6, 10), after: "2025-01-01T12:00:00Z", count: 1), ["2025-07-04"])
        // The 30th of the 12th month, in years where it has 29 days.
        XCTAssertEqual(try next(date(.chinese, 12, 30), after: "2026-12-28T12:00:00Z", count: 1), ["2027-02-05"])
        // Adar I is only in leap years; in others it's Adar.
        XCTAssertEqual(try next(date(.hebrew, 6, 14), after: "2026-12-28T12:00:00Z", count: 2), ["2027-02-21", "2028-03-12"])
        // The 30th of Heshvan is the 1st of Kislev in a year with 29.
        XCTAssertEqual(try next(date(.hebrew, 2, 30), after: "2023-10-20T12:00:00Z", count: 1), ["2023-11-14"])
        // 29 February.
        XCTAssertEqual(try next(date(.gregorian, 2, 29), after: "2027-01-01T12:00:00Z", count: 2),
                       ["2027-02-28", "2028-02-29"])
    }

    func testTheDayNeverMovesWithTheTimeZone() throws {
        let birthday = try date(.chinese, 1, 1)
        for name in ["Pacific/Kiritimati", "Asia/Shanghai", "UTC", "America/Los_Angeles", "Pacific/Pago_Pago"] {
            let zone = try XCTUnwrap(TimeZone(identifier: name))
            XCTAssertEqual(try next(birthday, after: "2026-12-28T12:00:00Z", in: zone, count: 1), ["2027-02-06"], name)
        }
        // 23:30 on the day in New York is already the next day in Shanghai.
        let late = "2027-02-07T04:30:00Z"
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        XCTAssertEqual(try next(birthday, after: late, in: newYork, count: 1), ["2027-02-06"])
        XCTAssertEqual(try next(birthday, after: late, in: shanghai, count: 1), ["2028-01-26"])
        // The host may be behind the phone, so the last days go too: at this
        // moment Kiritimati is on the 8th and Pago Pago on the 6th.
        let kiritimati = try XCTUnwrap(TimeZone(identifier: "Pacific/Kiritimati"))
        let far = birthday.json(now: try moment("2027-02-07T10:30:00Z"), timeZone: kiritimati)
        XCTAssertEqual((far?["occurrences"] as? [String])?.first, "2027-02-06")
        let sent = birthday.json(now: try moment("2027-02-06T17:00:00Z"), timeZone: shanghai)
        XCTAssertEqual((sent?["occurrences"] as? [String])?.first, "2027-02-06")
    }

    // MARK: What's a date

    func testOnlyADateConduitCanNameIsKept() throws {
        let gregorian = Calendar(identifier: .gregorian)
        XCTAssertNil(PhoneContactDate(kind: .birthday, parts: DateComponents(calendar: gregorian, month: 4, day: 12)))
        XCTAssertNil(PhoneContactDate(kind: .birthday, parts: DateComponents(month: 4, day: 12)), "Which calendar isn't known")
        XCTAssertNil(PhoneContactDate(kind: .anniversary, parts: DateComponents(month: 4)))
        XCTAssertNil(PhoneContactDate(kind: .anniversary, parts: DateComponents(month: 2, day: 30)))
        XCTAssertEqual(PhoneContactDate(kind: .anniversary, parts: DateComponents(month: 4, day: 12))?.calendar, "gregorian")
        // No year, Contacts' placeholder year, and another calendar's year are all left out.
        XCTAssertNil(try date(.gregorian, 6, 12).json()?["year"])
        XCTAssertNil(try date(.gregorian, 6, 12, year: 1604).json()?["year"])
        XCTAssertNil(try date(.hebrew, 1, 10, year: 5753).json()?["year"])
        let wedding = try XCTUnwrap(date(.gregorian, 6, 12, year: 2015).json())
        XCTAssertEqual(wedding["year"] as? Int, 2015)
        XCTAssertNil(wedding["occurrences"], "The host works a Gregorian date out itself")
    }

    func testTheCardsOwnLabelsDecideWhatIsRead() {
        let contact = CNMutableContact()
        contact.givenName = "Mei"
        contact.nonGregorianBirthday = DateComponents(calendar: Calendar(identifier: .chinese), month: 8, day: 15)
        func dated(_ label: String?, _ month: Int, _ day: Int) -> CNLabeledValue<NSDateComponents> {
            CNLabeledValue(label: label, value: DateComponents(month: month, day: day) as NSDateComponents)
        }
        contact.dates = [dated("Anniversary", 1, 1), dated("wedding anniversary", 2, 2), dated(CNLabelOther, 3, 3),
                         dated(nil, 4, 4), dated(CNLabelDateAnniversary, 6, 12), dated(CNLabelDateAnniversary, 6, 12)]
        let person = PhonePerson(contact: contact)
        XCTAssertEqual(person?.otherDates?.map(\.kind), [.birthday, .anniversary])
        XCTAssertEqual(person?.otherDates?.map(\.month), [8, 6])
        XCTAssertNil(person?.json["dates"], "Read for the switches, sent only once turned on")
        contact.dates = (1...6).map { dated(CNLabelDateAnniversary, $0, 1) }
        XCTAssertEqual(PhonePerson(contact: contact)?.otherDates?.count, PhoneContactDate.maximumAnniversaries + 1)
    }

    // MARK: Consent

    private func mei() throws -> PhonePerson {
        var person = PhonePerson(id: "p_mei", name: "Mei", relation: "sister", birthday: "1990-10-03", contactID: "C-mei")
        person.otherDates = [try date(.chinese, 8, 15), try date(.gregorian, 6, 12, year: 2015)]
        return person
    }

    func testEachDateGoesOnlyWhileItsSwitchIsOn() throws {
        var person = try mei()
        let dates = try XCTUnwrap(person.otherDates)
        XCTAssertNil(person.json["dates"])
        person.share(dates[1], true)
        XCTAssertEqual((person.json["dates"] as? [[String: Any]])?.map { $0["kind"] as? String }, ["anniversary"])
        // On an older plugin only the one left on is offered, to turn it off.
        XCTAssertEqual(person.offeredDates(pluginTakesThem: false), [dates[1]])
        XCTAssertEqual(person.offeredDates(pluginTakesThem: true), dates)
        person.share(dates[0], true)
        XCTAssertEqual((person.json["dates"] as? [[String: Any]])?.count, 2)
        person.share(dates[0], false)
        person.share(dates[1], false)
        XCTAssertNil(person.sharedDates)
        XCTAssertNil(person.json["dates"])
        XCTAssertEqual(person.offeredDates(pluginTakesThem: false), [])
        XCTAssertEqual(person.json["birthday"] as? String, "1990-10-03")
    }

    func testAPeopleListSavedBeforeTheDatesStillLoads() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("people-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("people.json")
        let saved = #"[{"id":"p_1","name":"Sam","relation":"wife","phones":[],"emails":[],"birthday":"--04-12","contactID":"C-1"}]"#
        try Data(saved.utf8).write(to: url)
        let suite = "PhoneContactDates.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let people = PhonePeopleStore.load(from: defaults, url: url)
        XCTAssertEqual(people.map(\.relation), ["wife"])
        XCTAssertNil(people.first?.json["dates"])

        var person = try mei()
        person.share(try date(.chinese, 8, 15), true)
        XCTAssertTrue(PhonePeopleStore.save([person], to: defaults, url: url))
        XCTAssertEqual(PhonePeopleStore.load(from: defaults, url: url), [person])
    }

    /// Saved by a later version with a kind this one doesn't know: that date is left out, the people stay.
    func testADateOfAnUnknownKindIsLeftOutOfASavedList() throws {
        let known = #"{"kind":"anniversary","calendar":"gregorian","month":6,"day":12}"#
        let later = #"{"kind":"graduation","calendar":"gregorian","month":7,"day":1}"#
        let saved = #"[{"id":"p_1","name":"Mei","phones":[],"emails":[],"otherDates":[\#(later),\#(known)],"sharedDates":[\#(known),\#(later)]},"#
            + #"{"id":"p_2","name":"Sam","relation":"wife","phones":[{"number":"1"}],"emails":[],"otherDates":[\#(later)],"sharedDates":[\#(later)]}]"#
        let people = try JSONDecoder().decode([PhonePerson].self, from: Data(saved.utf8))
        let date = try date(.gregorian, 6, 12)
        XCTAssertEqual(people[0].otherDates, [date])
        XCTAssertEqual(people[0].sharedDates, [date])
        XCTAssertEqual(people[1].otherDates, [])
        XCTAssertNil(people[1].sharedDates)
        XCTAssertEqual(people[1].phones, [.init(number: "1")])
        XCTAssertEqual(try JSONDecoder().decode([PhonePerson].self, from: JSONEncoder().encode(people)), people)
    }

    func testAYesStaysWithItsDateAndGoesWithIt() throws {
        var kept = try mei()
        let moon = try date(.chinese, 8, 15), wedding = try date(.gregorian, 6, 12, year: 2015)
        kept.share(moon, true)
        kept.share(wedding, true)
        func read(_ fresh: PhonePerson, over person: PhonePerson) -> PhonePerson {
            PhonePeopleStore.refreshed([person], reads: ["C-mei": .person(fresh)], found: [:], access: .full).people[0]
        }
        // Read again, or picked again: the switches stay.
        var fresh = try mei()
        fresh.relation = nil
        XCTAssertEqual(read(fresh, over: kept).sharedDates, [moon, wedding])
        XCTAssertEqual(PhonePeopleStore.merging([fresh], into: [kept]).first?.sharedDates, [moon, wedding])
        XCTAssertEqual(PhonePeopleStore.merging([fresh], into: [kept]).first?.relation, "sister")
        // An anniversary added beside one that's on is asked about.
        var more = fresh
        let second = try date(.gregorian, 9, 1)
        more.otherDates?.append(second)
        XCTAssertEqual(read(more, over: kept).sharedDates, [moon, wedding])
        XCTAssertEqual((read(more, over: kept).json["dates"] as? [[String: Any]])?.count, 2)
        // So is one that was changed on the card.
        var changed = fresh
        changed.otherDates?[1] = second
        XCTAssertEqual(read(changed, over: kept).sharedDates, [moon])
        // Gone from the card, then back: off, and asked about again.
        var without = fresh
        without.otherDates?.removeAll { $0 == wedding }
        let after = read(without, over: kept)
        XCTAssertEqual(after.sharedDates, [moon])
        XCTAssertEqual(read(fresh, over: after).sharedDates, [moon])
        // A read that left the dates out takes nothing away.
        without.otherDates = nil
        XCTAssertEqual(read(without, over: kept).sharedDates, [moon, wedding])
        XCTAssertEqual(read(without, over: kept).otherDates, kept.otherDates)
        // Never turned on: a read turns nothing on.
        XCTAssertNil(read(fresh, over: try mei()).sharedDates)
    }

    func testASwitchSaysWhatItIsAndWhenItNextFalls() throws {
        let now = try moment("2026-12-28T12:00:00Z")
        // The day itself in a zone behind GMT, not the day before.
        let zone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let birthday = PhoneDateWords(try date(.chinese, 8, 15), now: now, timeZone: zone, locale: Locale(identifier: "en_US"))
        XCTAssertTrue(birthday.title.contains("Chinese Calendar"), birthday.title)
        XCTAssertTrue(birthday.next?.contains("September 15, 2027") == true, birthday.next ?? "nil")
        let wedding = PhoneDateWords(try date(.gregorian, 6, 12), now: now, timeZone: zone, locale: Locale(identifier: "en_US"))
        XCTAssertTrue(wedding.next?.contains("June 12, 2027") == true, wedding.next ?? "nil")
    }
}
