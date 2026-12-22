import XCTest
@testable import Conduit

final class ChatOpenTraceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!

    func testStagesCarryTheirOffsetAndOwnDuration() throws {
        var trace = ChatOpenTrace(startedAt: start)
        trace.note("Saved copy shown, 40 rows", at: start.addingTimeInterval(0.05))
        trace.note("Chat resume", since: start.addingTimeInterval(0.1), at: start.addingTimeInterval(1.3))
        trace.finish("opened", at: start.addingTimeInterval(1.9))

        XCTAssertEqual(trace.stages.map(\.label), ["Saved copy shown, 40 rows", "Chat resume (1.2 s)"])
        XCTAssertEqual(trace.stages.count, 2)
        XCTAssertEqual(trace.stages[0].offset, 0.05, accuracy: 0.001)
        XCTAssertEqual(trace.stages[1].offset, 1.3, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(trace.total), 1.9, accuracy: 0.001)
        XCTAssertEqual(trace.outcome, "opened")
    }

    func testTheReportListsWhatHappenedAndNothingIdentifying() {
        var trace = ChatOpenTrace(startedAt: start)
        trace.note("Chat resume", since: start, at: start.addingTimeInterval(2.46))
        trace.finish("opened", at: start.addingTimeInterval(3))
        let lines = trace.report(timeZone: utc).split(separator: "\n").map(String.init)

        XCTAssertEqual(lines.first, "Chat open at 08:00:00, opened after 3.0 s")
        XCTAssertEqual(lines.dropFirst().first, "  +2.5 s  Chat resume (2.5 s)")
    }

    func testLongDurationsReadInWholeSeconds() {
        XCTAssertEqual(ChatOpenTrace.seconds(0.04), "0.0 s")
        XCTAssertEqual(ChatOpenTrace.seconds(9.94), "9.9 s")
        XCTAssertEqual(ChatOpenTrace.seconds(12.4), "12 s")
        XCTAssertEqual(ChatOpenTrace.seconds(-3), "0.0 s")
    }

    func testAFinishedOpenTakesNoMoreStagesAndKeepsItsFirstOutcome() throws {
        var trace = ChatOpenTrace(startedAt: start)
        trace.finish("failed", at: start.addingTimeInterval(1))
        trace.note("Late step", at: start.addingTimeInterval(2))
        trace.finish("opened", at: start.addingTimeInterval(3))

        XCTAssertTrue(trace.stages.isEmpty)
        XCTAssertEqual(trace.outcome, "failed")
        XCTAssertEqual(try XCTUnwrap(trace.total), 1, accuracy: 0.001)
    }

    func testStagesPastTheCapAreCountedNotKept() {
        var trace = ChatOpenTrace(startedAt: start)
        for index in 0..<(ChatOpenTrace.maximumStages + 3) {
            trace.note("Step \(index)", at: start.addingTimeInterval(Double(index)))
        }
        trace.finish("opened", at: start.addingTimeInterval(99))

        XCTAssertEqual(trace.stages.count, ChatOpenTrace.maximumStages)
        XCTAssertEqual(trace.droppedStages, 3)
        XCTAssertTrue(trace.report(timeZone: utc).hasSuffix("3 more steps not listed"))
    }

    func testHistoryKeepsFinishedOpensNewestFirstAndBoundsThem() {
        var history = ChatOpenHistory()
        XCTAssertNil(history.report(timeZone: utc))

        var running = ChatOpenTrace(startedAt: start)
        history.keep(running)
        XCTAssertTrue(history.opens.isEmpty, "a running open is not kept")

        for index in 0..<(ChatOpenHistory.maximumOpens + 2) {
            var trace = ChatOpenTrace(startedAt: start.addingTimeInterval(Double(index) * 60))
            trace.finish("opened", at: start.addingTimeInterval(Double(index) * 60 + 1))
            history.keep(trace)
        }
        XCTAssertEqual(history.opens.count, ChatOpenHistory.maximumOpens)
        XCTAssertEqual(history.opens.first?.startedAt, start.addingTimeInterval(2 * 60))

        running.note("Chat resume", at: start.addingTimeInterval(5))
        let report = history.report(running: running, timeZone: utc) ?? ""
        let headings = report.split(separator: "\n").filter { $0.hasPrefix("Chat open at") }
        XCTAssertEqual(headings.count, ChatOpenHistory.maximumOpens + 1)
        XCTAssertTrue(headings.first?.hasSuffix("still running") == true, "the running open leads")
        XCTAssertTrue(report.hasPrefix("Conduit chat opens since launch (newest first, 13 shown)"))
    }
}
