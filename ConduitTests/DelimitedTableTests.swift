//
//  DelimitedTableTests.swift
//  ConduitTests
//
//  When a CSV or TSV file is a table, what sorting and filtering do to it,
//  and what stays after the file is read again. The cases are the desktop's
//  (its delimitedTable.test.ts), so both apps agree on the same file.
//

import XCTest
@testable import Conduit

final class DelimitedTableTests: XCTestCase {
    private func rows(_ path: String, _ text: String) -> [[String]]? { DelimitedTable(path: path, text: text)?.rows }

    func testQuotedSeparatorsLinesAndEmptyFieldsStayAsWritten() {
        XCTAssertEqual(rows("/r/file.CSV", "\u{FEFF},,Title\r\n\"one, two\",\"x\r\ny\",\"\"\"ok\"\"\"\r  ,🌱,\n"),
                       [["", "", "Title"], ["one, two", "x\r\ny", "\"ok\""], ["  ", "🌱", ""]])
        XCTAssertEqual(rows("C:\\a.tsv", "\"a\tb\"\tx,y\n1\t"), [["a\tb", "x,y"], ["1", ""]])
        XCTAssertEqual(rows("x.csv", ","), [["", ""]])
        XCTAssertEqual(rows("x.csv", "=1+2,<img src=x>\nhttps://a.example,**b**"),
                       [["=1+2", "<img src=x>"], ["https://a.example", "**b**"]])
    }

    func testAnyDoubtKeepsThePlainText() {
        XCTAssertNil(rows("csv.txt", "a,b"))
        for text in ["", "a;b", "a\tb", "a,b\nx", "a,b\nx,y,z", "a,b\n\nx,y", "\"a\",\"x", "\"a\"b,c", "a,b\"", "a,\0", "a,\u{FFFD}"] {
            XCTAssertNil(rows("x.csv", text), text)
        }
    }

    func testATableStopsAtItsLimits() {
        XCTAssertEqual(rows("x.csv", String(repeating: "a,b\n", count: 5_000))?.count, 5_000)
        XCTAssertEqual(rows("x.csv", String(repeating: ",", count: 63))?.first?.count, 64)
        for text in [String(repeating: "a,b\n", count: 5_001), String(repeating: ",", count: 64),
                     String(repeating: String(repeating: ",", count: 10) + "\n", count: 5_000),
                     "a," + String(repeating: "x", count: 16_385),
                     String(repeating: "a," + String(repeating: "x", count: 8_192) + "\n", count: 64)] {
            XCTAssertNil(rows("x.csv", text))
        }
    }

    private func order(_ values: [String], descending: Bool = false, header: Bool = true) -> [Int]? {
        let text = (header ? ["Amount,Key"] : []) + values.map { "\($0),k" }
        return DelimitedTable(path: "x.csv", text: text.joined(separator: "\n"))?
            .ordered(header: header, by: .init(column: 0, descending: descending))
    }

    func testNumbersSortByTheirExactValueAndBlanksComeLastBothWays() {
        let large = String(repeating: "9", count: 64)
        let values = ["", "-2", "-10", "2", "10", "0.2", "0.11", "-0.00", "+00", "0", "  ",
                      "-1" + large, "-2" + large, "02.000", "1" + large, "1" + large.dropFirst() + "8",
                      "-0.01", "-0.001", "0." + String(repeating: "0", count: 63) + "1"]
        XCTAssertEqual(order(values), [13, 12, 3, 2, 17, 18, 8, 9, 10, 19, 7, 6, 4, 14, 5, 16, 15, 1, 11])
        XCTAssertEqual(order(values, descending: true), [15, 16, 5, 4, 14, 6, 7, 19, 8, 9, 10, 18, 17, 2, 3, 12, 13, 1, 11])
    }

    func testOneWordMakesTheColumnSortAsText() {
        for label in ["Bay 1", "1e3", "=10+1", ".5", "1.", " 3", "+"] {
            XCTAssertEqual(order([label, "0.2", "0.11"], header: false)?.filter { $0 > 0 }, [1, 2], label)
            // Set apart as the header, it leaves numbers only.
            let table = DelimitedTable(path: "x.csv", text: "\(label),a\n0.2,b\n0.11,c")
            XCTAssertEqual(table?.ordered(header: true, by: .init(column: 0, descending: false)), [2, 1], label)
        }
        XCTAssertEqual(order(["Bay 20", "Bay 3", "Bay 1"]), [3, 2, 1])
    }

    func testTheFilterMatchesWordsAsTyped() throws {
        let table = try XCTUnwrap(DelimitedTable(path: "x.csv", text: "a,a\n10,A.*\n2,b\n10,a.*\n1,c"))
        let all = table.ordered(header: true, by: nil)
        XCTAssertEqual(table.matching("A.*", in: all), [1, 3])
        XCTAssertEqual(table.matching("", in: all), [1, 2, 3, 4])
        XCTAssertEqual(table.matching("zzz", in: all), [])
        let accents = try XCTUnwrap(DelimitedTable(path: "x.csv", text: "a\u{301},x\nb,y"))
        XCTAssertEqual(accents.matching("A", in: [0, 1]), [0])
    }

    @MainActor
    func testAFileReadAgainKeepsItsFilterAndSortUnlessItsColumnsChange() throws {
        let model = DelimitedTableModel(try XCTUnwrap(DelimitedTable(path: "x.csv", text: "Name,Cost\nA,3\nB,2")))
        XCTAssertEqual(model.records, [1, 2])
        model.toggleSort(1)
        model.setQuery("b")
        XCTAssertEqual(model.records, [2])
        model.show(try XCTUnwrap(DelimitedTable(path: "x.csv", text: "Name,Cost\nA,3\nB,2\nBee,1")))
        XCTAssertEqual(model.records, [3, 2])
        XCTAssertEqual(model.query, "b")
        model.show(try XCTUnwrap(DelimitedTable(path: "x.csv", text: "Name,Cost,Note\nA,3,\nB,2,")))
        XCTAssertEqual(model.records, [1, 2])
        XCTAssertNil(model.sort)
        XCTAssertEqual(model.query, "")
    }

    @MainActor
    func testPagesAndTheHeaderSwitch() throws {
        func text(_ count: Int) -> String { "ID,Name\n" + (0..<count).map { "\($0),n" }.joined(separator: "\n") }
        let model = DelimitedTableModel(try XCTUnwrap(DelimitedTable(path: "x.csv", text: text(60))))
        XCTAssertEqual(model.pages, 3)
        model.go(to: 2)
        XCTAssertEqual(Array(model.pageRecords), Array(51...60))
        // Fewer rows now: the last page there is.
        model.show(try XCTUnwrap(DelimitedTable(path: "x.csv", text: text(30))))
        XCTAssertEqual(Array(model.pageRecords), Array(26...30))
        XCTAssertEqual(model.heading(0), "ID")
        model.setHeader(false)
        XCTAssertEqual(model.page, 0)
        XCTAssertEqual(model.total, 31)
        XCTAssertNil(model.heading(0))
        // Ascending, descending, then the file's order.
        model.setHeader(true)
        model.toggleSort(0)
        XCTAssertEqual(model.pageRecords.first, 1)
        model.toggleSort(0)
        XCTAssertEqual(model.pageRecords.first, 30)
        model.toggleSort(0)
        XCTAssertNil(model.sort)
        XCTAssertEqual(model.pageRecords.first, 1)
    }

    @MainActor
    func testTheHeaderSwitchStaysAsLeftWhileTheFileHasOneRow() throws {
        let model = DelimitedTableModel(try XCTUnwrap(DelimitedTable(path: "x.csv", text: "a,b\nc,d")))
        model.setHeader(false)
        model.show(try XCTUnwrap(DelimitedTable(path: "x.csv", text: "a,b")))
        model.show(try XCTUnwrap(DelimitedTable(path: "x.csv", text: "a,b\nc,d")))
        XCTAssertEqual(model.header, false)
        XCTAssertEqual(model.records, [0, 1])
        // Left alone, it comes on with the second row.
        let grown = DelimitedTableModel(try XCTUnwrap(DelimitedTable(path: "x.csv", text: "a,b")))
        XCTAssertEqual(grown.header, false)
        grown.show(try XCTUnwrap(DelimitedTable(path: "x.csv", text: "a,b\nc,d")))
        XCTAssertEqual(grown.header, true)
    }

    @MainActor
    func testTheFilterAndSortOutlastShowSourceAndAnEditOfTheSameFile() throws {
        let reader = DelimitedTableReader()
        let first = try XCTUnwrap(reader.table(path: "/r/a.csv", text: "Name,Cost\nA,3\nB,2"))
        let model = reader.model(for: first, at: "/r/a.csv")
        model.setQuery("b")
        model.toggleSort(1)
        // Text that isn't a table for a while.
        XCTAssertNil(reader.table(path: "/r/a.csv", text: "Name,Cost\nA"))
        let saved = try XCTUnwrap(reader.table(path: "/r/a.csv", text: "Name,Cost\nA,3\nB,2\nBee,1"))
        let again = reader.model(for: saved, at: "/r/a.csv")
        XCTAssertEqual(ObjectIdentifier(again), ObjectIdentifier(model))
        again.show(saved)
        XCTAssertEqual(again.records, [3, 2])
    }

    @MainActor
    func testEachOpenFileKeepsItsOwnFilterUntilItsTabCloses() throws {
        let reader = DelimitedTableReader()
        let text = "Name,Cost\nA,3\nB,2"
        let first = reader.model(for: try XCTUnwrap(reader.table(path: "/r/a.csv", text: text)), at: "/r/a.csv")
        first.setQuery("b")
        first.setHeader(false)
        // Another table's tab starts fresh and leaves the first one's alone.
        let second = reader.model(for: try XCTUnwrap(reader.table(path: "/r/b.csv", text: text)), at: "/r/b.csv")
        XCTAssertEqual(second.query, "")
        second.setQuery("a")
        reader.keep(only: ["/r/a.csv", "/r/b.csv"])
        let back = reader.model(for: try XCTUnwrap(reader.table(path: "/r/a.csv", text: text)), at: "/r/a.csv")
        XCTAssertEqual(back.query, "b")
        XCTAssertEqual(back.header, false)
        // Closed while the other stays open, then opened again.
        reader.keep(only: ["/r/b.csv"])
        let reopened = reader.model(for: try XCTUnwrap(reader.table(path: "/r/a.csv", text: text)), at: "/r/a.csv")
        XCTAssertEqual(reopened.query, "")
        XCTAssertEqual(reopened.header, true)
        let kept = reader.model(for: try XCTUnwrap(reader.table(path: "/r/b.csv", text: text)), at: "/r/b.csv")
        XCTAssertEqual(kept.query, "a")
    }

    @MainActor
    func testTheTextIsReadOnceForManyDraws() throws {
        let reader = DelimitedTableReader()
        let first = try XCTUnwrap(reader.table(path: "/r/a.csv", text: "a,b\n1,2"))
        XCTAssertEqual(reader.table(path: "/r/a.csv", text: "a,b\n1,2"), first)
        XCTAssertNotEqual(reader.table(path: "/r/a.csv", text: "a,b\n1,3"), first)
        XCTAssertNil(reader.table(path: "/r/a.txt", text: "a,b\n1,2"))
        // The same letters spelled longer, now past a cell's limit.
        XCTAssertEqual(reader.table(path: "/r/a.csv", text: "a," + String(repeating: "\u{E9}", count: 10_000))?.columns, 2)
        XCTAssertNil(reader.table(path: "/r/a.csv", text: "a," + String(repeating: "e\u{301}", count: 10_000)))
    }

    func testAFileWithNoEditorOpensAsATableOnlyWhenAllOfItIsOne() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("stored")
        let text = "Name,Note\nA,\"one, two\"\n"
        try Data(text.utf8).write(to: file)
        let read = await DelimitedDocument.read(fileAt: file, name: "Costs", filename: "costs.csv")
        XCTAssertEqual(read?.text, text)
        XCTAssertEqual(read?.name, "Costs")
        XCTAssertNil(read?.editor)
        // The sheet hides an environment file's text, so Quick Look keeps it.
        let environment = await DelimitedDocument.read(fileAt: file, name: ".env.csv", filename: ".env.csv")
        XCTAssertNil(environment)
        let otherType = await DelimitedDocument.read(fileAt: file, name: "Costs", filename: "costs.txt")
        XCTAssertNil(otherType)
        try Data("a,b\nuneven".utf8).write(to: file)
        let uneven = await DelimitedDocument.read(fileAt: file, name: "Costs", filename: "costs.csv")
        XCTAssertNil(uneven)
        try Data([0x61, 0x2C, 0xFF, 0xFE]).write(to: file)
        let notText = await DelimitedDocument.read(fileAt: file, name: "Costs", filename: "costs.csv")
        XCTAssertNil(notText)
        let encoded = "data:text/csv;base64," + Data(text.utf8).base64EncodedString()
        let fromDataURL = await DelimitedDocument.read(dataURL: encoded, name: "Costs", filename: "costs.csv")
        XCTAssertEqual(fromDataURL?.text, text)
    }
}
