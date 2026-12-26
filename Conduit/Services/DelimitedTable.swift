//
//  DelimitedTable.swift
//  Conduit
//
//  A whole CSV or TSV file as rows, for reading as a table. The rules are the
//  desktop's (its delimitedTable.ts, by stephenlthorn in desktop#2481): only a
//  complete, rectangular file is a table, since a partial one can hide rows or
//  put a value under the wrong heading. Any doubt keeps the plain text.
//

import Foundation

struct DelimitedTable: Equatable, Sendable {
    static let maxUnits = 512 * 1024
    static let maxRecords = 5_000
    static let maxColumns = 64
    static let maxCells = 50_000
    static let maxFieldUnits = 16_384
    /// The most bytes a file within `maxUnits` can take as UTF-8.
    static let maxBytes = maxUnits * 3 + 3

    struct Sort: Equatable, Sendable {
        let column: Int
        let descending: Bool
    }

    /// Two readings of the same text are two tables: comparing one costs
    /// nothing however many cells it has.
    private let id = UUID()
    /// Every record as written, the first one included, each as wide.
    @EqualityIgnored private(set) var rows: [[String]]

    var columns: Int { rows[0].count }

    static func names(_ path: String) -> Bool { separator(of: path) != nil }

    private static func separator(of path: String) -> UInt8? {
        let name = path.lowercased()
        if name.hasSuffix(".csv") { return UInt8(ascii: ",") }
        if name.hasSuffix(".tsv") { return UInt8(ascii: "\t") }
        return nil
    }

    /// Nil when the text isn't a table Conduit can vouch for: another type,
    /// too large, uneven rows, fewer than two columns, unbalanced quotes, or
    /// characters no text file holds.
    init?(path: String, text: String) {
        guard let separator = Self.separator(of: path), !text.isEmpty,
              text.utf8.count <= Self.maxBytes, text.utf16.count <= Self.maxUnits else { return nil }
        let quote = UInt8(ascii: "\""), cr = UInt8(ascii: "\r"), lf = UInt8(ascii: "\n")
        // Bytes, not characters: Swift reads CR LF as one character.
        let bytes = Array(text.utf8)
        let end = bytes.count
        for (index, byte) in bytes.enumerated() {
            if byte < 0x20, byte != 0x09, byte != lf, byte != cr { return nil }
            // U+FFFD: the text was already damaged when it was read.
            if byte == 0xEF, index + 2 < end, bytes[index + 1] == 0xBF, bytes[index + 2] == 0xBD { return nil }
        }

        var rows: [[String]] = []
        var row: [String] = []
        var cells = 0
        var at = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        while at <= end {
            cells += 1
            guard row.count < Self.maxColumns, rows.count < Self.maxRecords, cells <= Self.maxCells else { return nil }
            let value: String
            if at < end, bytes[at] == quote {
                at += 1
                var field: [UInt8] = []
                var closed = false
                while at < end {
                    if bytes[at] != quote {
                        field.append(bytes[at])
                        at += 1
                    } else if at + 1 < end, bytes[at + 1] == quote {
                        field.append(quote)
                        at += 2
                    } else {
                        at += 1
                        closed = true
                        break
                    }
                }
                guard closed else { return nil }
                value = String(decoding: field, as: UTF8.self)
            } else {
                let start = at
                while at < end, bytes[at] != separator, bytes[at] != cr, bytes[at] != lf {
                    if bytes[at] == quote { return nil }
                    at += 1
                }
                value = String(decoding: bytes[start..<at], as: UTF8.self)
            }
            guard value.utf16.count <= Self.maxFieldUnits else { return nil }
            row.append(value)
            if at < end, bytes[at] == separator {
                at += 1
                continue
            }
            guard row.count >= 2, rows.isEmpty || row.count == rows[0].count else { return nil }
            rows.append(row)
            row = []
            if at == end { break }
            if bytes[at] == cr {
                at += 1
                if at < end, bytes[at] == lf { at += 1 }
            } else if bytes[at] == lf {
                at += 1
            } else {
                return nil
            }
            if at == end { break }
        }
        self.rows = rows
    }

    /// The rows by their place in the file, sorted: numbers by their exact
    /// value where every filled cell of the column is one, any other column
    /// as text the way Files sorts names. Blank cells come last both ways,
    /// and equal ones keep the file's order.
    func ordered(header: Bool, by sort: Sort?) -> [Int] {
        let records = Array((header ? 1 : 0)..<rows.count)
        guard let sort, sort.column < columns else { return records }
        let keys = rows.enumerated().map { index, row in
            header && index == 0 ? DecimalKey.blank : DecimalKey(row[sort.column])
        }
        let isText = keys.contains(.text)
        return records.sorted { a, b in
            if keys[a] == .blank || keys[b] == .blank {
                return keys[a] == keys[b] ? a < b : keys[b] == .blank
            }
            let order: ComparisonResult
            if !isText, case .number(let left) = keys[a], case .number(let right) = keys[b] {
                order = left.compare(right)
            } else {
                order = rows[a][sort.column].localizedStandardCompare(rows[b][sort.column])
            }
            if order == .orderedSame { return a < b }
            return order == (sort.descending ? .orderedDescending : .orderedAscending)
        }
    }

    /// Those of `records` with `query` in any cell, as typed but for case.
    /// Compared as bytes, as the desktop does: Swift takes a letter and an
    /// accent written after it for one character, so `a` would miss it.
    func matching(_ query: String, in records: [Int]) -> [Int] {
        let needle = query.lowercased()
        guard !needle.isEmpty else { return records }
        return records.filter { rows[$0].contains { $0.lowercased().utf8.contains(needle.utf8) } }
    }
}

/// What a cell sorts by. A number is compared digit by digit, never as a
/// `Double`, which would call long ones equal.
private enum DecimalKey: Equatable {
    case blank
    case text
    case number(ExactDecimal)

    init(_ value: String) {
        let blanks = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
        if value.unicodeScalars.allSatisfy(blanks.contains) {
            self = .blank
        } else if let number = ExactDecimal(value) {
            self = .number(number)
        } else {
            self = .text
        }
    }
}

private struct ExactDecimal: Equatable {
    private let negative: Bool
    /// The digits before the point without leading zeros, and those after it
    /// without trailing ones.
    private let whole: [UInt8]
    private let fraction: [UInt8]

    /// An optional sign, digits, and an optional point with digits after it.
    init?(_ value: String) {
        var digits = Array(value.utf8)[...]
        var minus = false
        if let sign = digits.first, sign == UInt8(ascii: "-") || sign == UInt8(ascii: "+") {
            minus = sign == UInt8(ascii: "-")
            digits = digits.dropFirst()
        }
        let parts = digits.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        let zero = UInt8(ascii: "0")
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { (zero...UInt8(ascii: "9")).contains($0) } })
        else { return nil }
        whole = Array(parts[0].drop { $0 == zero })
        var after = parts.count == 2 ? Array(parts[1]) : []
        while after.last == zero { after.removeLast() }
        fraction = after
        negative = minus && !(whole.isEmpty && after.isEmpty)
    }

    func compare(_ other: ExactDecimal) -> ComparisonResult {
        if negative != other.negative { return negative ? .orderedAscending : .orderedDescending }
        if self == other { return .orderedSame }
        let smaller = whole.count != other.whole.count ? whole.count < other.whole.count
            : whole != other.whole ? whole.lexicographicallyPrecedes(other.whole)
            : fraction.lexicographicallyPrecedes(other.fraction)
        return smaller != negative ? .orderedAscending : .orderedDescending
    }
}

/// The table drawn from a file's text, read once however often its view is
/// drawn again. A sheet keeps one, with what each open file's table shows, so
/// the filter, sort and page are still there after Show Source, an edit or
/// another tab.
@MainActor
final class DelimitedTableReader {
    private var path: String?
    private var text: String?
    private var table: DelimitedTable?
    private var kept: [String: DelimitedTableModel] = [:]

    func model(for table: DelimitedTable, at path: String) -> DelimitedTableModel {
        if let model = kept[path] { return model }
        let model = DelimitedTableModel(table)
        kept[path] = model
        return model
    }

    /// Only the files still open: one closed and opened again starts over.
    func keep(only paths: [String]) {
        kept = kept.filter { paths.contains($0.key) }
    }

    func table(path: String, text: String) -> DelimitedTable? {
        guard DelimitedTable.names(path) else { return nil }
        // Swift calls two spellings of an accented letter equal; their
        // lengths tell them apart, and the limits count length.
        if self.path != path || self.text != text || self.text?.utf8.count != text.utf8.count {
            self.path = path
            self.text = text
            table = DelimitedTable(path: path, text: text)
        }
        return table
    }
}
