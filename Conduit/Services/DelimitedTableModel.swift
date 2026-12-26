//
//  DelimitedTableModel.swift
//  Conduit
//
//  What a CSV or TSV table shows: its filter, sort and page. Only the view
//  changes; the file's text is never touched.
//

import Combine
import Foundation

@MainActor
final class DelimitedTableModel: ObservableObject {
    static let pageSize = 25
    /// The widest a column is drawn, in characters; longer values wrap.
    static let widestColumn = 32

    private(set) var table: DelimitedTable
    /// Each column's width in characters, over every row so that sorting,
    /// filtering and paging never move the columns.
    private(set) var widths: [Int]
    /// The rows in the order shown, before the filter.
    private var order: [Int]

    @Published private(set) var header: Bool
    /// The header switch as the person left it. A file of one row shows that
    /// row whatever it says.
    private var wantsHeader = true
    @Published private(set) var query = ""
    @Published private(set) var sort: DelimitedTable.Sort?
    /// The rows the filter leaves, by their place in the file.
    @Published private(set) var records: [Int]
    @Published private(set) var page = 0

    init(_ table: DelimitedTable) {
        self.table = table
        widths = Self.widths(of: table)
        header = table.rows.count > 1
        order = table.ordered(header: table.rows.count > 1, by: nil)
        records = order
    }

    var pages: Int { max(1, (records.count + Self.pageSize - 1) / Self.pageSize) }
    var pageRecords: ArraySlice<Int> { records.dropFirst(page * Self.pageSize).prefix(Self.pageSize) }
    /// Every row there is to show, the header left out.
    var total: Int { order.count }

    /// A column's own heading, or nil where the file gives it none.
    func heading(_ column: Int) -> String? {
        guard header else { return nil }
        let name = table.rows[0][column]
        return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : name
    }

    func setHeader(_ on: Bool) {
        wantsHeader = on
        header = on && table.rows.count > 1
        reorder()
        page = 0
    }

    func setQuery(_ text: String) {
        guard text != query else { return }
        query = text
        records = table.matching(query, in: order)
        page = 0
    }

    /// Ascending, then descending, then the file's own order again.
    func toggleSort(_ column: Int) {
        if sort?.column != column {
            sort = .init(column: column, descending: false)
        } else {
            sort = sort?.descending == true ? nil : .init(column: column, descending: true)
        }
        reorder()
        page = 0
    }

    func go(to page: Int) {
        self.page = min(max(0, page), pages - 1)
    }

    /// The same file read again: rows Hermes added keep the filter and the
    /// sort, and other columns start over.
    func show(_ next: DelimitedTable) {
        guard next != table else { return }
        let sameColumns = next.columns == table.columns
        table = next
        widths = Self.widths(of: next)
        if !sameColumns {
            wantsHeader = true
            query = ""
            sort = nil
            page = 0
        }
        header = wantsHeader && next.rows.count > 1
        reorder()
        go(to: page)
    }

    private func reorder() {
        order = table.ordered(header: header, by: sort)
        records = table.matching(query, in: order)
    }

    private static func widths(of table: DelimitedTable) -> [Int] {
        var widths = Array(repeating: 6, count: table.columns)
        for row in table.rows {
            for (column, value) in row.enumerated() where widths[column] < widestColumn {
                var width = 0
                for scalar in value.unicodeScalars {
                    // CJK and emoji take the room of two letters.
                    width += scalar.value >= 0x1100 ? 2 : 1
                    if width >= widestColumn { break }
                }
                widths[column] = min(widestColumn, max(widths[column], width))
            }
        }
        return widths
    }
}
