import XCTest
@testable import Conduit

/// When a message was sent, as its row says it (issue 3855): the time
/// today, the day's word yesterday, the day and month before that.
extension ChatTypographyTests {
    func testTodaysMessageShowsOnlyItsTime() {
        let now = Date()
        XCTAssertEqual(
            MessageTimestampFormatter.displayString(for: now, now: now),
            now.formatted(date: .omitted, time: .shortened)
        )
    }

    func testYesterdaysMessageNamesTheDay() throws {
        let calendar = Calendar.current
        let now = Date()
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now))
        let shown = MessageTimestampFormatter.displayString(for: yesterday, now: now)
        let time = yesterday.formatted(date: .omitted, time: .shortened)
        XCTAssertTrue(shown.hasSuffix(" \(time)"), shown)
        XCTAssertNotEqual(shown, time)
        // A word, not a date: the day is named rather than numbered.
        let word = shown.dropLast(time.count + 1)
        XCTAssertFalse(word.contains { $0.isNumber }, shown)
    }

    func testAnOlderMessageShowsItsDayAndMonth() throws {
        let calendar = Calendar.current
        let now = Date()
        let older = try XCTUnwrap(calendar.date(byAdding: .day, value: -10, to: now))
        let shown = MessageTimestampFormatter.displayString(for: older, now: now)
        let dayMonth = older.formatted(.dateTime.day(.twoDigits).month(.twoDigits))
        XCTAssertTrue(shown.contains(dayMonth) || calendar.component(.year, from: older) != calendar.component(.year, from: now), shown)
        XCTAssertTrue(shown.contains(older.formatted(date: .omitted, time: .shortened)), shown)
    }

    func testAMessageFromAnotherYearShowsTheYear() throws {
        let calendar = Calendar.current
        let now = Date()
        let lastYear = try XCTUnwrap(calendar.date(byAdding: .year, value: -1, to: now))
        let shown = MessageTimestampFormatter.displayString(for: lastYear, now: now)
        XCTAssertEqual(
            shown,
            lastYear.formatted(.dateTime.day(.twoDigits).month(.twoDigits).year(.twoDigits).hour().minute())
        )
    }
}
