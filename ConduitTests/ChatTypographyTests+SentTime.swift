import XCTest
@testable import Conduit

/// When a message was sent, as its row says it (issue 3855): the time
/// today, the day's word yesterday, the day and month before that, in the
/// locale passed (the App Language's in the app).
extension ChatTypographyTests {
    private var sentTimeCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Sao_Paulo")!
        return calendar
    }

    private func sentTimeDate(_ day: Int, _ hour: Int = 14, _ minute: Int = 32, year: Int = 2026) -> Date {
        sentTimeCalendar.date(from: DateComponents(year: year, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func sentTime(_ date: Date, _ identifier: String) -> String {
        MessageTimestampFormatter.displayString(
            for: date,
            now: sentTimeDate(4, 19, 30),
            calendar: sentTimeCalendar,
            locale: Locale(identifier: identifier)
        )
    }

    func testTodaysMessageShowsOnlyItsTime() {
        XCTAssertEqual(sentTime(sentTimeDate(4), "pt_BR"), "14:32")
    }

    func testAMessageFromJustPastMidnightOnAClockAheadShowsOnlyItsTime() {
        // The hour's padding is the system's ("0:10" or "00:10"); no day
        // word or date before it is the point.
        let shown = sentTime(sentTimeDate(5, 0, 10), "pt_BR")
        XCTAssertTrue(shown.hasSuffix(":10"), shown)
        XCTAssertFalse(shown.contains(" ") || shown.contains("/"), shown)
    }

    func testYesterdayAndTheDayBeforeAreNamedInPortuguese() {
        // The words are the system's; their case and spelling can move
        // between releases, the day named before the time can't.
        XCTAssertTrue(sentTime(sentTimeDate(3), "pt_BR").lowercased().hasPrefix("ontem "))
        XCTAssertTrue(sentTime(sentTimeDate(2), "pt_BR").lowercased().hasPrefix("anteontem "))
        XCTAssertTrue(sentTime(sentTimeDate(2), "pt_BR").hasSuffix(" 14:32"))
    }

    func testTheDayBeforeYesterdayIsNumberedWhereTheLanguageHasNoWord() {
        XCTAssertTrue(sentTime(sentTimeDate(3), "en_US").lowercased().hasPrefix("yesterday "))
        let shown = sentTime(sentTimeDate(2), "en_US")
        XCTAssertTrue(shown.contains("12/02"), shown)
    }

    func testAnOlderMessageShowsItsDayAndMonthInTheLocalesOrder() {
        let shown = sentTime(sentTimeDate(1), "pt_BR")
        XCTAssertTrue(shown.contains("01/12"), shown)
        XCTAssertTrue(shown.contains("14:32"), shown)
    }

    func testAMessageFromAnotherYearShowsTheYear() {
        let shown = sentTime(sentTimeDate(1, year: 2025), "pt_BR")
        XCTAssertTrue(shown.contains("01/12/25"), shown)
    }
}
