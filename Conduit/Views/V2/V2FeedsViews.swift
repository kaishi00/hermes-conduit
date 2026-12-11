//
//  V2FeedsViews.swift
//  Conduit
//
//  Inbox feeds (FeedsClient): once a feed exists, the Inbox is a mailbox.
//  All unread and the scheduled jobs' runs on top, then the feeds, pinned
//  first and muted last, searched once there are more than a few. A feed
//  opens its reports, newest first, each read on its own; a report opens
//  with its body, links, Mark as Unread and Ask Hermes. A feed's settings
//  sheet has its name, group, push level, how long it keeps reports, the
//  address and token its senders use, and rotate and delete.
//

import SwiftUI

extension FeedSeverity {
    var tint: Color {
        switch self {
        case .info: return .secondary
        case .warning: return .orange
        case .critical: return .red
        }
    }
}

/// Shows the mailbox once the stores the Inbox reads have a feed, and the
/// scheduled jobs' list (`jobs`) until then.
struct V2InboxFeedsGate<Jobs: View>: View {
    let appState: AppState
    @ObservedObject var model: FeedsListModel
    @ViewBuilder let jobs: () -> Jobs

    var body: some View {
        Group {
            if model.rows.isEmpty {
                jobs()
            } else {
                V2FeedsMailbox(appState: appState, model: model)
            }
        }
        .task(id: appState.activeDashboardID) { await appState.refreshFeeds() }
    }
}

/// The Inbox with feeds: All unread, Scheduled jobs, then each feed.
struct V2FeedsMailbox: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    @ObservedObject var model: FeedsListModel
    @State private var query = ""
    @State private var settings: FeedRow?

    /// Past this many feeds the list gets a search field.
    static let searchFrom = 8

    var body: some View {
        let shown = FeedsListModel.matching(model.rows, query: query)
        let active = shown.filter { !$0.feed.muted }
        let muted = shown.filter(\.feed.muted)
        List {
            if query.isEmpty {
                Section {
                    NavigationLink {
                        V2FeedReportsPage(appState: appState, model: model, scope: .allUnread)
                    } label: {
                        mailboxRow(AppLocalization.string("All unread"), symbol: "tray.full",
                                   count: model.unread, critical: model.rows.contains { !$0.feed.muted && $0.feed.criticalUnread > 0 })
                    }
                    .accessibilityIdentifier("inbox.feeds.unread")
                    if !appState.isHermesInboxUnsupported {
                        NavigationLink {
                            V2InboxPageGate(appState: appState, root: false, jobsOnly: true)
                        } label: {
                            mailboxRow(AppLocalization.string("Scheduled jobs"), symbol: "clock.arrow.circlepath",
                                       count: appState.inboxUnreadCount, critical: false)
                        }
                        .accessibilityIdentifier("inbox.feeds.jobs")
                    }
                }
                .listRowBackground(Color.primary.opacity(0.04))
            }
            if !active.isEmpty {
                Section(AppLocalization.string("Feeds")) {
                    ForEach(active) { feedLink($0) }
                }
                .listRowBackground(Color.primary.opacity(0.04))
            }
            if !muted.isEmpty {
                Section(AppLocalization.string("Muted")) {
                    ForEach(muted) { feedLink($0) }
                }
                .listRowBackground(Color.primary.opacity(0.04))
            }
            if shown.isEmpty, !query.isEmpty {
                Text("Nothing here matches.")
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .refreshable {
            await appState.refreshFeeds()
            if !appState.isHermesInboxUnsupported { await appState.refreshHermesInbox() }
        }
        .modifier(V2FeedsSearch(enabled: model.rows.count > Self.searchFrom, query: $query))
        .sheet(item: $settings) { row in
            V2FeedSettingsSheet(appState: appState, model: model, row: row)
        }
    }

    private func mailboxRow(_ title: String, symbol: String, count: Int, critical: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(Color.conduitAccent)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(title)
                .scaledFont(.body.weight(.medium))
            Spacer(minLength: 8)
            V2FeedCount(count: count, critical: critical)
        }
        .padding(.vertical, 2)
    }

    private func feedLink(_ row: FeedRow) -> some View {
        NavigationLink {
            V2FeedReportsPage(appState: appState, model: model, scope: .feed(row))
        } label: {
            V2FeedRowLabel(row: row)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if row.feed.unread > 0 {
                Button {
                    markAllRead(row)
                } label: {
                    Label(AppLocalization.string("Mark All as Read"), systemImage: "envelope.open")
                }
                .tint(.conduitAccent)
            }
        }
        .swipeActions(edge: .trailing) {
            Button {
                change(row, ["muted": !row.feed.muted])
            } label: {
                Label(row.feed.muted ? AppLocalization.string("Unmute") : AppLocalization.string("Mute"),
                      systemImage: row.feed.muted ? "bell" : "bell.slash")
            }
            .tint(.indigo)
            Button {
                settings = row
            } label: {
                Label(AppLocalization.string("Settings"), systemImage: "gearshape")
            }
            .tint(.gray)
        }
        .contextMenu {
            if row.feed.unread > 0 {
                Button {
                    markAllRead(row)
                } label: {
                    Label(AppLocalization.string("Mark All as Read"), systemImage: "envelope.open")
                }
            }
            Button {
                change(row, ["pinned": !row.feed.pinned])
            } label: {
                Label(row.feed.pinned ? AppLocalization.string("Unpin") : AppLocalization.string("Pin"),
                      systemImage: row.feed.pinned ? "pin.slash" : "pin")
            }
            Button {
                change(row, ["muted": !row.feed.muted])
            } label: {
                Label(row.feed.muted ? AppLocalization.string("Unmute") : AppLocalization.string("Mute"),
                      systemImage: row.feed.muted ? "bell" : "bell.slash")
            }
            Button {
                settings = row
            } label: {
                Label(AppLocalization.string("Settings"), systemImage: "gearshape")
            }
        }
        .accessibilityIdentifier("inbox.feed.\(row.feed.id)")
    }

    /// Marks read what the feed had when the list was read: a report filed
    /// since stays unread.
    private func markAllRead(_ row: FeedRow) {
        Haptics.selection()
        let upTo = row.feed.latestAt ?? Date()
        Task {
            do {
                try await appState.feedsClient(for: row.source).readAll(feed: row.feed.id, upTo: upTo)
            } catch {
                appState.showNotice(AppLocalization.string("Couldn't update the read state."),
                                    systemImage: "exclamationmark.triangle.fill")
            }
            await appState.refreshFeeds()
        }
    }

    private func change(_ row: FeedRow, _ changes: [String: Any]) {
        Haptics.selection()
        Task {
            do {
                let feed = try await appState.feedsClient(for: row.source).update(row.feed.id, changes)
                model.replace(feed, in: row.source)
            } catch {
                appState.showNotice(FeedsListModel.describe(error), systemImage: "exclamationmark.triangle.fill")
            }
        }
    }
}

/// The mailbox's search field, only once there are enough feeds to need it.
private struct V2FeedsSearch: ViewModifier {
    let enabled: Bool
    @Binding var query: String

    func body(content: Content) -> some View {
        if enabled {
            content.pageSearchable(text: $query, prompt: Text(AppLocalization.string("Search feeds")))
        } else {
            content
        }
    }
}

/// An unread count, red while a critical report is among them.
struct V2FeedCount: View {
    let count: Int
    let critical: Bool

    var body: some View {
        if count > 0 {
            Text(verbatim: count > 999 ? "999+" : "\(count)")
                .scaledFont(.caption.weight(.semibold))
                .monospacedDigit()
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(critical ? Color.red : Color.conduitAccent, in: Capsule())
                .foregroundStyle(.white)
                .accessibilityLabel(AppLocalization.string("\(count) unread"))
        }
    }
}

/// A feed's row: its name, whose it is, its newest report and its unread count.
struct V2FeedRowLabel: View {
    let row: FeedRow

    var body: some View {
        let feed = row.feed
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: feed.latestSeverity == .critical && feed.criticalUnread > 0
                  ? FeedSeverity.critical.symbol : "dot.radiowaves.left.and.right")
                .foregroundStyle(feed.criticalUnread > 0 ? Color.red : Color.conduitAccent)
                .frame(width: 24)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: feed.name)
                        .scaledFont(.body.weight(feed.unread > 0 ? .semibold : .regular))
                        .lineLimit(1)
                    if feed.pinned {
                        Image(systemName: "pin.fill")
                            .scaledFont(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(AppLocalization.string("Pinned"))
                    }
                    if feed.muted {
                        Image(systemName: "bell.slash")
                            .scaledFont(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(AppLocalization.string("Muted"))
                    }
                }
                if let detail = Self.detail(row) {
                    Text(verbatim: detail)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let latest = feed.latestTitle {
                    Text(verbatim: latest)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                if let at = feed.latestAt {
                    Text(at, format: .relative(presentation: .named))
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                V2FeedCount(count: feed.unread, critical: feed.criticalUnread > 0)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// Whose feed it is (another profile's, a bot's or another host's) and its group.
    static func detail(_ row: FeedRow) -> String? {
        let parts = [row.source.label, row.feed.group.isEmpty ? nil : row.feed.group].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A feed's reports, or every feed's unread ones.
struct V2FeedReportsPage: View {
    enum Scope: Hashable {
        case feed(FeedRow)
        case allUnread
    }

    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    @ObservedObject var model: FeedsListModel
    let scope: Scope

    @State private var reports: [FeedReportRow] = []
    @State private var next: String?
    @State private var phase: FeedsListModel.Phase = .idle
    @State private var severity: FeedSeverity?
    @State private var unreadOnly = false
    @State private var loadingMore = false
    @State private var settings: FeedRow?
    @State private var generation = 0

    /// The feed as the list has it now (a rename shows at once).
    private var feedRow: FeedRow? {
        guard case .feed(let row) = scope else { return nil }
        return model.rows.first { $0.id == row.id } ?? row
    }

    private var title: String {
        feedRow?.feed.name ?? AppLocalization.string("All unread")
    }

    private struct Reading: Equatable {
        let dashboard: UUID?
        let severity: FeedSeverity?
        let unreadOnly: Bool
    }

    var body: some View {
        content
            .navigationTitle(Text(verbatim: title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { menu }
            }
            .task(id: Reading(dashboard: appState.activeDashboardID, severity: severity, unreadOnly: unreadOnly)) {
                await load()
            }
            .sheet(item: $settings) { row in
                V2FeedSettingsSheet(appState: appState, model: model, row: row)
            }
    }

    @ViewBuilder
    private var content: some View {
        if reports.isEmpty, case .failed(let message) = phase {
            ContentUnavailableView {
                Label(AppLocalization.string("Reports couldn't load"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: message)
            } actions: {
                Button("Try Again") { Task { await load() } }
            }
        } else if reports.isEmpty, phase != .loaded {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if reports.isEmpty {
            ContentUnavailableView {
                Label(scope == .allUnread || unreadOnly ? AppLocalization.string("All caught up")
                        : AppLocalization.string("No reports yet"),
                      systemImage: "tray")
            } description: {
                if case .feed = scope, !unreadOnly, severity == nil {
                    Text(AppLocalization.string("Reports your scripts and services post to this feed show here. Its address and token are in Settings."))
                }
            }
        } else {
            List {
                ForEach(reports) { row in
                    NavigationLink {
                        V2FeedReportView(appState: appState, row: row) { read in
                            setRead(row, read, sent: true)
                        }
                    } label: {
                        V2FeedReportLabel(row: row, showsFeed: scope == .allUnread)
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        Button {
                            setRead(row, !row.report.read, sent: false)
                        } label: {
                            Label(row.report.read ? AppLocalization.string("Mark as Unread") : AppLocalization.string("Mark as Read"),
                                  systemImage: row.report.read ? "envelope.badge" : "envelope.open")
                        }
                        .tint(.conduitAccent)
                    }
                    .onAppear {
                        if row.id == reports.last?.id { Task { await loadMore() } }
                    }
                }
                if loadingMore {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .refreshable { await load() }
        }
    }

    private var menu: some View {
        Menu {
            if case .feed = scope {
                Toggle(AppLocalization.string("Unread Only"), isOn: $unreadOnly)
            }
            Picker(selection: $severity) {
                Text(AppLocalization.string("Every Severity")).tag(FeedSeverity?.none)
                ForEach(FeedSeverity.allCases, id: \.self) { level in
                    Label(level.title, systemImage: level.symbol).tag(FeedSeverity?.some(level))
                }
            } label: {
                Label(AppLocalization.string("Severity"), systemImage: "line.3.horizontal.decrease")
            }
            .pickerStyle(.menu)
            if reports.contains(where: { !$0.report.read }) {
                Button {
                    Task { await markAllRead() }
                } label: {
                    Label(AppLocalization.string("Mark All as Read"), systemImage: "envelope.open")
                }
            }
            if let feedRow {
                Button {
                    settings = feedRow
                } label: {
                    Label(AppLocalization.string("Settings"), systemImage: "gearshape")
                }
            }
        } label: {
            Image(systemName: severity == nil && !unreadOnly ? "ellipsis.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel(AppLocalization.string("More"))
    }

    /// The stores this page reads: the feed's own, or every store's unread.
    private var sources: [FeedSource] {
        if let feedRow { return [feedRow.source] }
        return Array(Set(model.rows.filter { !$0.feed.muted && $0.feed.unread > 0 }.map(\.source)))
    }

    private func load() async {
        generation += 1
        let reading = generation
        if reports.isEmpty { phase = .loading }
        var read: [FeedReportRow] = []
        var failure: Error?
        var nextCursor: String?
        for source in sources {
            do {
                let page = try await appState.feedsClient(for: source).reports(
                    feed: feedRow?.feed.id, unread: scope == .allUnread || unreadOnly, severity: severity,
                    limit: feedRow == nil ? 100 : 50)
                guard reading == generation else { return }
                // All unread leaves a muted feed's reports out, as its count does.
                let muted = Set(model.rows.filter { $0.source == source && $0.feed.muted }.map(\.feed.id))
                read += page.reports.filter { feedRow != nil || !muted.contains($0.feedID) }
                    .map { FeedReportRow(source: source, report: $0) }
                if feedRow != nil { nextCursor = page.next }
            } catch {
                guard reading == generation, !(error is CancellationError) else { return }
                failure = failure ?? error
            }
        }
        guard reading == generation else { return }
        reports = read.sorted { $0.report.at > $1.report.at }
        next = nextCursor
        phase = failure.map { .failed(FeedsListModel.describe($0)) } ?? .loaded
        if let failure, !reports.isEmpty {
            appState.showNotice(FeedsListModel.describe(failure), systemImage: "exclamationmark.triangle.fill")
        }
    }

    private func loadMore() async {
        guard let feedRow, let cursor = next, !loadingMore else { return }
        let reading = generation
        loadingMore = true
        defer { loadingMore = false }
        do {
            let page = try await appState.feedsClient(for: feedRow.source).reports(
                feed: feedRow.feed.id, unread: unreadOnly, severity: severity, before: cursor)
            guard reading == generation else { return }
            let have = Set(reports.map(\.id))
            reports += page.reports.map { FeedReportRow(source: feedRow.source, report: $0) }.filter { !have.contains($0.id) }
            next = page.next
        } catch {
            guard reading == generation, !(error is CancellationError) else { return }
            next = nil
        }
    }

    /// Shows a report read or unread at once, sends it unless the report's
    /// own view already did, and reads the counts again.
    private func setRead(_ row: FeedReportRow, _ read: Bool, sent: Bool) {
        if let index = reports.firstIndex(where: { $0.id == row.id }) { reports[index].report.read = read }
        if !sent { Haptics.selection() }
        Task {
            if !sent {
                do {
                    try await appState.feedsClient(for: row.source).mark([row.report.id], read: read)
                } catch {
                    if let index = reports.firstIndex(where: { $0.id == row.id }) { reports[index].report.read = !read }
                    appState.showNotice(AppLocalization.string("Couldn't update the read state."),
                                        systemImage: "exclamationmark.triangle.fill")
                }
            }
            await appState.refreshFeeds()
        }
    }

    /// Marks read what this page shows, up to its newest report per store:
    /// one filed since stays unread.
    private func markAllRead() async {
        Haptics.selection()
        var failed = false
        for source in Set(reports.map(\.source)) {
            guard let newest = reports.filter({ $0.source == source }).map(\.report.at).max() else { continue }
            do {
                try await appState.feedsClient(for: source).readAll(feed: feedRow?.feed.id, upTo: newest)
            } catch {
                failed = true
            }
        }
        if failed {
            appState.showNotice(AppLocalization.string("Couldn't update the read state."),
                                systemImage: "exclamationmark.triangle.fill")
        }
        await appState.refreshFeeds()
        await load()
    }
}

/// A report's row: unread dot, severity, title, a line of its body, when.
struct V2FeedReportLabel: View {
    let row: FeedReportRow
    /// All unread names each report's feed.
    var showsFeed = false

    var body: some View {
        let report = row.report
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(report.read ? Color.clear : Color.conduitAccent)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if report.severity != .info {
                        Image(systemName: report.severity.symbol)
                            .foregroundStyle(report.severity.tint)
                            .accessibilityLabel(report.severity.title)
                    }
                    Text(verbatim: report.title)
                        .scaledFont(.subheadline.weight(report.read ? .regular : .semibold))
                        .foregroundStyle(report.read ? .secondary : .primary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Text(report.at, format: .relative(presentation: .named))
                        .scaledFont(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if showsFeed {
                    Text(verbatim: [report.feedName, row.source.label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                let excerpt = report.body.trimmingCharacters(in: .whitespacesAndNewlines)
                if !excerpt.isEmpty {
                    Text(verbatim: String(excerpt.prefix(300)))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(report.read ? AppLocalization.string("Read") : AppLocalization.string("Unread"))
    }
}

/// One report as its sender wrote it. Opening it marks it read.
struct V2FeedReportView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    @State var row: FeedReportRow
    /// The list's copy follows: read on open, or Mark as Unread.
    var onRead: (Bool) -> Void = { _ in }
    /// In a sheet over the app (a tapped push): a Done button.
    var inSheet = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        let report = row.report
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 6) {
                    Label(report.severity.title, systemImage: report.severity.symbol)
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(report.severity == .info ? Color.secondary : report.severity.tint)
                    Text(verbatim: "·")
                        .foregroundStyle(.secondary)
                    Text(report.at.formatted(date: .abbreviated, time: .shortened))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: report.title)
                    .scaledFont(.title3.weight(.semibold))
                    .textSelection(.enabled)
                Text(verbatim: [report.feedName, row.source.label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                if !report.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    MarkdownText(source: report.body)
                }
                if !report.links.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(report.links, id: \.self) { link in
                            Button {
                                openURL(link.url)
                            } label: {
                                Label {
                                    Text(verbatim: link.title)
                                        .lineLimit(1)
                                } icon: {
                                    Image(systemName: "link")
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                Button {
                    Haptics.selection()
                    let asked = row
                    if inSheet { dismiss() }
                    Task { await appState.askHermes(about: asked) }
                } label: {
                    Label(AppLocalization.string("Ask Hermes"), systemImage: "bubble.left.and.text.bubble.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 8)
                .accessibilityIdentifier("feed.report.ask")
            }
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(Text(verbatim: report.feedName))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        mark(read: !row.report.read)
                    } label: {
                        Label(row.report.read ? AppLocalization.string("Mark as Unread") : AppLocalization.string("Mark as Read"),
                              systemImage: row.report.read ? "envelope.badge" : "envelope.open")
                    }
                    Button {
                        UIPasteboard.general.string = AppState.feedReportPrompt(row.report)
                        Haptics.selection()
                    } label: {
                        Label(AppLocalization.string("Copy"), systemImage: "doc.on.doc")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(AppLocalization.string("More"))
            }
            if inSheet {
                ToolbarItem(placement: .topBarLeading) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
        .task {
            if !row.report.read { mark(read: true) }
        }
    }

    private func mark(read: Bool) {
        let was = row.report.read
        row.report.read = read
        onRead(read)
        Task {
            do {
                try await appState.feedsClient(for: row.source).mark([row.report.id], read: read)
            } catch {
                row.report.read = was
                onRead(was)
            }
            await appState.refreshFeeds()
        }
    }
}

/// A tapped push's report, over whatever is on screen.
struct V2FeedReportSheet: View {
    let appState: AppState
    let row: FeedReportRow

    var body: some View {
        NavigationStack {
            V2FeedReportView(appState: appState, row: row, inSheet: true)
        }
    }
}

/// New feed: a name and how its reports reach the phone, in a profile
/// the user picks when the Inbox reads more than one. Its settings open
/// next, with the address and token to give the sender.
struct V2FeedCreateSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    @ObservedObject var model: FeedsListModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var push: FeedPush = .badge
    @State private var source: FeedSource
    @State private var saving = false
    @State private var failure: String?
    @State private var created: FeedRow?

    init(appState: AppState, model: FeedsListModel) {
        self.appState = appState
        _model = ObservedObject(wrappedValue: model)
        _source = State(initialValue: appState.feedSources.first ?? FeedSource(profile: appState.activeProfile))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(AppLocalization.string("Name"), text: $name)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("feed.create.name")
                } footer: {
                    Text(AppLocalization.string("For example Backups, Home Assistant or Server checks."))
                }
                Section {
                    Picker(AppLocalization.string("Notifications"), selection: $push) {
                        ForEach(FeedPush.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                } footer: {
                    Text(AppLocalization.string("A critical report notifies on Badge only too."))
                }
                let sources = appState.feedSources
                if sources.count > 1 {
                    Section {
                        Picker(AppLocalization.string("Keep in"), selection: $source) {
                            ForEach(sources, id: \.self) { source in
                                Text(verbatim: source.label ?? appState.profileDisplayName(source.profile)).tag(source)
                            }
                        }
                    } footer: {
                        Text(AppLocalization.string("Hermes in that profile can read this feed's reports."))
                    }
                }
                if let failure {
                    Section {
                        Text(verbatim: failure)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(Text(AppLocalization.string("New Feed")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button(AppLocalization.string("Create")) { Task { await create() } }
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationDestination(item: $created) { row in
                V2FeedSettingsForm(appState: appState, model: model, row: row) { dismiss() }
                    .navigationBarBackButtonHidden()
            }
        }
    }

    private func create() async {
        saving = true
        defer { saving = false }
        failure = nil
        do {
            let feed = try await appState.feedsClient(for: source).create(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines), push: push)
            model.replace(feed, in: source)
            created = FeedRow(source: source, feed: feed)
            Task { await appState.refreshFeeds() }
        } catch {
            failure = FeedsListModel.describe(error)
        }
    }
}

/// A feed's settings in a sheet of its own.
struct V2FeedSettingsSheet: View {
    let appState: AppState
    @ObservedObject var model: FeedsListModel
    let row: FeedRow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            V2FeedSettingsForm(appState: appState, model: model, row: row) { dismiss() }
        }
    }
}

/// Name, group, pinned, muted, push level and how long reports stay; the
/// address and token senders use, a curl line to try it, the host's
/// listener; rotate the token and delete the feed.
struct V2FeedSettingsForm: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    @ObservedObject var model: FeedsListModel
    let row: FeedRow
    let close: () -> Void

    @State private var name: String
    @State private var group: String
    @State private var keepDays: Int
    @State private var rotating = false
    @State private var deleting = false
    @State private var failure: String?
    @State private var listenerSaving = false

    init(appState: AppState, model: FeedsListModel, row: FeedRow, close: @escaping () -> Void) {
        self.appState = appState
        _model = ObservedObject(wrappedValue: model)
        self.row = row
        self.close = close
        _name = State(initialValue: row.feed.name)
        _group = State(initialValue: row.feed.group)
        _keepDays = State(initialValue: row.feed.keepDays)
    }

    /// The feed as the list has it now: a change the host answered shows.
    private var feed: FeedSummary {
        model.rows.first { $0.id == row.id }?.feed ?? row.feed
    }

    private var listener: FeedListener? {
        model.listeners[row.source]
    }

    private var address: String? {
        guard let path = feed.path, let listener else { return nil }
        return FeedsClient.address(path: path, listener: listener, dashboardURL: appState.feedDashboardURL(for: row.source))
    }

    var body: some View {
        Form {
            Section {
                TextField(AppLocalization.string("Name"), text: $name)
                    .onSubmit { save(["name": name.trimmingCharacters(in: .whitespacesAndNewlines)]) }
                TextField(AppLocalization.string("Group"), text: $group, prompt: Text(AppLocalization.string("None")))
                    .onSubmit { save(["group": group.trimmingCharacters(in: .whitespacesAndNewlines)]) }
                Toggle(AppLocalization.string("Pinned"), isOn: Binding(get: { feed.pinned }, set: { save(["pinned": $0]) }))
                Toggle(AppLocalization.string("Muted"), isOn: Binding(get: { feed.muted }, set: { save(["muted": $0]) }))
            } footer: {
                Text(AppLocalization.string("A muted feed sends no notifications and stays out of All unread."))
            }
            Section {
                Picker(AppLocalization.string("Notifications"), selection: Binding(get: { feed.push }, set: { save(["push": $0.rawValue]) })) {
                    ForEach(FeedPush.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Stepper(value: $keepDays, in: 1...365) {
                    LabeledContent(AppLocalization.string("Keep reports"), value: Self.days(keepDays))
                } onEditingChanged: { editing in
                    if !editing, keepDays != feed.keepDays { save(["keep_days": keepDays]) }
                }
            } footer: {
                Text(AppLocalization.string("A critical report notifies on Badge only too."))
            }
            Section {
                if let address {
                    copyRow(AppLocalization.string("Address"), value: address)
                    copyRow(AppLocalization.string("Token"), value: feed.token, masked: true)
                    Button {
                        UIPasteboard.general.string = FeedsClient.curl(address: address, token: feed.token)
                        appState.showNotice(AppLocalization.string("Copied"), systemImage: "doc.on.doc")
                    } label: {
                        Label(AppLocalization.string("Copy a Test Command"), systemImage: "terminal")
                    }
                } else {
                    Text(AppLocalization.string("The host isn't listening for reports. Turn it on below."))
                        .foregroundStyle(.secondary)
                }
                if let until = feed.oldTokenUntil, until > Date() {
                    Text(AppLocalization.string("The old token works until \(until.formatted(date: .omitted, time: .shortened))."))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text(AppLocalization.string("Sending reports"))
            } footer: {
                Text(AppLocalization.string("Post JSON with a title, and optionally a body in Markdown, a severity (info, warning or critical) and links, with the token as a Bearer token."))
            }
            if let listener {
                listenerSection(listener)
            }
            Section {
                Button {
                    rotating = true
                } label: {
                    Label(AppLocalization.string("New Token…"), systemImage: "arrow.triangle.2.circlepath")
                }
                Button(role: .destructive) {
                    deleting = true
                } label: {
                    Label(AppLocalization.string("Delete Feed…"), systemImage: "trash")
                }
            }
            if let failure {
                Section {
                    Text(verbatim: failure)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(Text(verbatim: feed.name))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(AppLocalization.string("Done")) {
                    saveText()
                    close()
                }
            }
        }
        .confirmationDialog(Text(AppLocalization.string("Make a new token?")), isPresented: $rotating, titleVisibility: .visible) {
            Button(AppLocalization.string("Replace Now"), role: .destructive) { rotate(keepOld: false) }
            Button(AppLocalization.string("Keep the Old One for a Day")) { rotate(keepOld: true) }
        } message: {
            Text(AppLocalization.string("Senders using the old token are refused once it stops working."))
        }
        .confirmationDialog(Text(AppLocalization.string("Delete this feed?")), isPresented: $deleting, titleVisibility: .visible) {
            Button(AppLocalization.string("Delete"), role: .destructive) { delete() }
        } message: {
            Text(AppLocalization.string("Its reports are deleted too. Senders are told the feed is gone."))
        }
    }

    /// "30 days", in the app's language.
    static func days(_ count: Int) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day]
        formatter.unitsStyle = .full
        var calendar = Calendar.current
        calendar.locale = AppLocalization.formattingLocale
        formatter.calendar = calendar
        return formatter.string(from: DateComponents(day: count)) ?? String(count)
    }

    private func copyRow(_ title: String, value: String, masked: Bool = false) -> some View {
        Button {
            UIPasteboard.general.string = value
            appState.showNotice(AppLocalization.string("Copied"), systemImage: "doc.on.doc")
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                Text(verbatim: masked ? String(repeating: "•", count: 12) + value.suffix(4) : value)
                    .scaledFont(.footnote.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
        .accessibilityHint(AppLocalization.string("Copies it"))
    }

    @ViewBuilder
    private func listenerSection(_ listener: FeedListener) -> some View {
        Section {
            Toggle(AppLocalization.string("Take reports"),
                   isOn: Binding(get: { listener.enabled }, set: { saveListener(enabled: $0) }))
                .disabled(listenerSaving)
            LabeledContent(AppLocalization.string("Status")) {
                switch listener.state {
                case .listening: Text(AppLocalization.string("Listening on port \(String(listener.port))"))
                case .taken: Text(AppLocalization.string("Port \(String(listener.port)) is in use")).foregroundStyle(.orange)
                case .off: Text(AppLocalization.string("Off")).foregroundStyle(.secondary)
                }
            }
            Picker(AppLocalization.string("Reachable from"), selection: Binding(get: { listener.bind }, set: { saveListener(bind: $0) })) {
                Text(AppLocalization.string("Like the dashboard")).tag("auto")
                Text(AppLocalization.string("This host only")).tag("local")
                Text(AppLocalization.string("The network")).tag("network")
            }
            .disabled(listenerSaving)
        } header: {
            Text(AppLocalization.string("Listener"))
        } footer: {
            Text(AppLocalization.string("One listener on the Hermes host takes every feed's reports. Only the host's owner can change it."))
        }
    }

    private func saveText() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedGroup = group.trimmingCharacters(in: .whitespacesAndNewlines)
        var changes: [String: Any] = [:]
        if !trimmedName.isEmpty, trimmedName != feed.name { changes["name"] = trimmedName }
        if trimmedGroup != feed.group { changes["group"] = trimmedGroup }
        if !changes.isEmpty { save(changes) }
    }

    private func save(_ changes: [String: Any]) {
        failure = nil
        Task {
            do {
                let updated = try await appState.feedsClient(for: row.source).update(row.feed.id, changes)
                model.replace(updated, in: row.source)
            } catch {
                failure = FeedsListModel.describe(error)
            }
        }
    }

    private func rotate(keepOld: Bool) {
        failure = nil
        Task {
            do {
                let updated = try await appState.feedsClient(for: row.source).rotate(row.feed.id, keepOld: keepOld)
                model.replace(updated, in: row.source)
            } catch {
                failure = FeedsListModel.describe(error)
            }
        }
    }

    private func delete() {
        failure = nil
        Task {
            do {
                try await appState.feedsClient(for: row.source).delete(row.feed.id)
                model.remove(row.feed.id, in: row.source)
                close()
                await appState.refreshFeeds()
            } catch FeedsClient.Failure.gone {
                model.remove(row.feed.id, in: row.source)
                close()
            } catch {
                failure = FeedsListModel.describe(error)
            }
        }
    }

    private func saveListener(enabled: Bool? = nil, bind: String? = nil) {
        listenerSaving = true
        failure = nil
        Task {
            defer { listenerSaving = false }
            do {
                _ = try await appState.feedsClient(for: row.source).saveListener(enabled: enabled, bind: bind)
                await appState.refreshFeeds()
            } catch {
                failure = FeedsListModel.describe(error)
            }
        }
    }
}
