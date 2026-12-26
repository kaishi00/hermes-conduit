//
//  DelimitedTableView.swift
//  Conduit
//
//  A CSV or TSV file as a table to read: filter it, tap a heading to sort,
//  25 rows a page. Every value is drawn as written, a formula, a link or
//  markup included. Show Source and the editor keep the file's own text.
//

import SwiftUI

struct DelimitedTableView: View {
    let table: DelimitedTable
    /// Kept by the sheet (`DelimitedTableReader`), which takes this view away
    /// while it shows the source or the editor.
    @ObservedObject var model: DelimitedTableModel
    @FocusState private var filtering: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.columnText) private var columnText
    /// One monospaced caption character, a little over its 7.42 points so a
    /// number never breaks at its last digit; it grows with Dynamic Type.
    @ScaledMetric(relativeTo: .caption) private var character: CGFloat = 7.5

    /// A change of rows fades in, unless Reduce Motion is on.
    private var motion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.16) }
    private var unit: CGFloat { character * (columnText?.scale ?? 1) }
    private var numberWidth: CGFloat { unit * CGFloat(max(2, String(model.table.rows.count).count)) + 20 }
    /// Two characters past the longest value: a heading's sort arrow.
    private func width(_ column: Int) -> CGFloat { unit * CGFloat(model.widths[column] + 2) + 20 }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if model.records.isEmpty {
                ContentUnavailableView {
                    Label(AppLocalization.string("No matches"), systemImage: "magnifyingglass")
                }
                .frame(maxHeight: .infinity)
            } else {
                grid
            }
            if model.pages > 1 {
                Divider()
                pager
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: table, initial: true) { _, next in model.show(next) }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(AppLocalization.string("Filter", table: .chat),
                          text: Binding(get: { model.query }, set: { model.setQuery($0) }))
                    .textFieldStyle(.plain)
                    .submitLabel(.done)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($filtering)
                    .onSubmit { filtering = false }
                    .accessibilityAddTraits(.isSearchField)
                    .accessibilityIdentifier("delimited.filter")
                if !model.query.isEmpty {
                    Button { model.setQuery("") } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, -12)
                    .padding(.trailing, -12)
                    .accessibilityLabel(AppLocalization.string("Clear search"))
                }
            }
            .scaledFont(.subheadline)
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            HStack(spacing: 12) {
                if model.table.rows.count > 1 {
                    Toggle(isOn: Binding(get: { model.header }, set: { on in withAnimation(motion) { model.setHeader(on) } })) {
                        Text(AppLocalization.string("First row is the header", table: .chat))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Text(verbatim: "\(model.records.count) / \(model.total)")
                    .monospacedDigit()
                    .accessibilityIdentifier("delimited.count")
            }
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var grid: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                headings
                Divider()
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.pageRecords, id: \.self) { index in
                            record(index)
                            Divider()
                        }
                    }
                }
                // Another page, order or filter starts at its first row.
                .id("\(model.page) \(model.sort.map { "\($0.column) \($0.descending)" } ?? "") \(model.query)")
            }
        }
        .coordinateSpace(.named("delimited.table"))
    }

    private var headings: some View {
        HStack(alignment: .top, spacing: 0) {
            number(Text(verbatim: "#"))
                .accessibilityHidden(true)
            ForEach(0..<model.table.columns, id: \.self) { heading($0) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func name(_ column: Int) -> String {
        model.heading(column) ?? AppLocalization.string("Column \(String(column + 1))", table: .chat)
    }

    private func heading(_ column: Int) -> some View {
        let sorted = model.sort?.column == column ? model.sort : nil
        return Button {
            Haptics.selection()
            withAnimation(motion) { model.toggleSort(column) }
        } label: {
            HStack(spacing: 3) {
                Text(verbatim: name(column))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                if let sorted {
                    Image(systemName: sorted.descending ? "chevron.down" : "chevron.up")
                        .scaledFont(.caption2.weight(.bold))
                        .accessibilityHidden(true)
                }
            }
            .scaledFont(.caption.weight(.semibold))
            .foregroundStyle(sorted == nil ? Color.secondary : Color.conduitAccent)
            .padding(.horizontal, 10)
            .frame(width: width(column), alignment: .leading)
            .frame(minHeight: 44, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Sorts the table by this column"))
        .accessibilityValue(sorted.map {
            Text($0.descending ? AppLocalization.string("Sorted descending", table: .chat)
                               : AppLocalization.string("Sorted ascending", table: .chat))
        } ?? Text(verbatim: ""))
        .accessibilityIdentifier("delimited.sort.\(column)")
    }

    private func record(_ index: Int) -> some View {
        HStack(alignment: .top, spacing: 0) {
            // Its place in the file, whatever the order shown.
            number(Text(verbatim: "\(index + 1)"))
            ForEach(Array(model.table.rows[index].enumerated()), id: \.offset) { column, value in
                Text(verbatim: value)
                    .scaledFont(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(width: width(column), alignment: .topLeading)
                    .accessibilityLabel(Text(verbatim: "\(name(column)), \(value)"))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The first column, which stays in place as the others scroll sideways.
    private func number(_ text: Text) -> some View {
        text
            .scaledFont(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .frame(width: numberWidth, alignment: .trailing)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Color(.systemBackground))
            .overlay(alignment: .trailing) {
                Rectangle().fill(Color(.separator)).frame(width: 0.5)
            }
            .zIndex(1)
            .visualEffect { content, proxy in
                content.offset(x: max(0, -proxy.frame(in: .named("delimited.table")).minX))
            }
    }

    private var pager: some View {
        HStack {
            step("chevron.left", AppLocalization.string("Previous Page", table: .chat), to: model.page - 1)
            Spacer()
            Text(AppLocalization.string("\(String(model.page + 1)) of \(String(model.pages))"))
                .scaledFont(.footnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("delimited.page")
            Spacer()
            step("chevron.right", AppLocalization.string("Next Page", table: .chat), to: model.page + 1)
        }
        .padding(.horizontal, 8)
    }

    private func step(_ symbol: String, _ label: String, to page: Int) -> some View {
        Button {
            Haptics.selection()
            withAnimation(motion) { model.go(to: page) }
        } label: {
            Image(systemName: symbol)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(!(0..<model.pages).contains(page))
        .accessibilityLabel(label)
    }
}

/// A CSV or TSV file that has no editor behind it (a sent or staged file, or
/// one Conduit can only read), opened as the same table in place of Quick
/// Look. Nil, so that Quick Look opens it as before, unless all of it is one,
/// and for an environment file's name, which the sheet would hide.
enum DelimitedDocument {
    static func read(fileAt file: URL, name: String, filename: String) async -> MarkdownDocument? {
        await document(name: name, filename: filename) {
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= DelimitedTable.maxBytes, let data = try? Data(contentsOf: file) else { return nil }
            return String(validating: data, as: UTF8.self)
        }
    }

    static func read(dataURL: String, name: String, filename: String) async -> MarkdownDocument? {
        await document(name: name, filename: filename) {
            MarkdownArtifact.completeText(from: dataURL, maxBytes: DelimitedTable.maxBytes)
        }
    }

    private static func document(name: String, filename: String,
                                 text: @escaping @Sendable () -> String?) async -> MarkdownDocument? {
        guard DelimitedTable.names(filename), !WorkspaceDocumentPolicy.isEnvironmentFile(filename) else { return nil }
        let table = await Task.detached(priority: .userInitiated) {
            text().flatMap { DelimitedTable(path: filename, text: $0) == nil ? nil : $0 }
        }.value
        guard let table, !Task.isCancelled else { return nil }
        return MarkdownDocument(name: name, path: filename, text: table, gatewayMediaDataURL: nil, gatewayMediaFiles: nil)
    }
}
