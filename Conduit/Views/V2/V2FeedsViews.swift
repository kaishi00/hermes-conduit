//
//  V2FeedsViews.swift
//  Conduit
//
//  Inbox feeds (FeedsClient): once a feed exists, the Inbox is a mailbox.
//  All unread and the scheduled jobs' runs on top, then the feeds: pinned
//  ones, each folder (a feed's group) opening its feeds, the rest, and the
//  muted last, searched once there are more than a few. A feed
//  opens its reports, newest first, each read on its own; a report opens
//  with its body, links, Mark as Unread and Ask Hermes. A feed's settings
//  sheet has its name, folder, which reports light the Inbox dot, push
//  level, how long it keeps reports, the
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

/// Shows the mailbox once the stores the Inbox reads have a feed (or their
/// feeds couldn't be read: it says so, with the scheduled jobs still a tap
/// away), and the scheduled jobs' list (`jobs`) until then.
struct V2InboxFeedsGate<Jobs: View>: View {
    let appState: AppState
    @ObservedObject var model: FeedsListModel
    @ViewBuilder let jobs: () -> Jobs

    var body: some View {
        Group {
            if model.rows.isEmpty, !model.phase.isFailed {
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
            if case .failed(let message) = model.phase, model.rows.isEmpty {
                Section {
                    Label(AppLocalization.string("Feeds couldn't load"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Text(verbatim: message)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Try Again") { Task { await appState.refreshFeeds() } }
                }
                .listRowBackground(Color.primary.opacity(0.04))
            }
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
            if query.isEmpty {
                // Pinned feeds on top, then each folder, then the feeds in none.
                let parts = FeedsListModel.sections(model.rows)
                if !parts.pinned.isEmpty || !parts.folders.isEmpty || !parts.loose.isEmpty {
                    Section(AppLocalization.string("Feeds")) {
                        ForEach(parts.pinned) { feedLink($0) }
                        ForEach(parts.folders) { folder in
                            NavigationLink {
                                V2FeedFolderPage(appState: appState, model: model, folder: folder)
                            } label: {
                                V2FeedFolderLabel(folder: folder)
                            }
                            .accessibilityIdentifier("inbox.folder.\(folder.id)")
                        }
                        ForEach(parts.loose) { feedLink($0) }
                    }
                    .listRowBackground(Color.primary.opacity(0.04))
                }
            } else if !active.isEmpty {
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
        V2FeedLink(appState: appState, model: model, row: row, settings: $settings)
    }
}

/// A feed's row in a list: it opens the feed's reports, with Mark All as
/// Read, Pin, Mute and Settings on a swipe or a hold.
struct V2FeedLink: View {
    let appState: AppState
    @ObservedObject var model: FeedsListModel
    let row: FeedRow
    @Binding var settings: FeedRow?

    var body: some View {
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
        let dashboard = appState.activeDashboardID
        Task {
            do {
                let feed = try await appState.feedsClient(for: row.source).update(row.feed.id, changes)
                model.replace(feed, in: row.source, askedOn: dashboard)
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

/// A folder's row: its name, its feeds' names and their unread count.
struct V2FeedFolderLabel: View {
    let folder: FeedFolder

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "folder")
                .foregroundStyle(folder.hasCriticalUnread ? Color.red : Color.conduitAccent)
                .frame(width: 24)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: folder.name)
                    .scaledFont(.body.weight(folder.unread > 0 ? .semibold : .regular))
                    .lineLimit(1)
                Text(verbatim: folder.rows.map(\.feed.name).joined(separator: ", "))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            V2FeedCount(count: folder.unread, critical: folder.hasCriticalUnread)
                .padding(.top, 2)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// A folder's feeds, as the list has them now: a feed moved out or into
/// it, or renamed, shows at once.
struct V2FeedFolderPage: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    @ObservedObject var model: FeedsListModel
    let folderID: String
    @Environment(\.dismiss) private var dismiss
    @State private var settings: FeedRow?
    @State private var name: String
    /// The feeds it showed last, from the folder tapped on: a feed moved
    /// out in the tick before the page first shows keeps it, as the ruling
    /// says, and the title is there from the first frame.
    @State private var shown: [FeedRow]

    init(appState: AppState, model: FeedsListModel, folder: FeedFolder) {
        self.appState = appState
        _model = ObservedObject(wrappedValue: model)
        folderID = folder.id
        _name = State(initialValue: folder.name)
        _shown = State(initialValue: folder.rows)
    }

    private var folder: FeedFolder? {
        FeedsListModel.sections(model.rows).folders.first { $0.id == folderID }
    }

    /// The folder, or one of the feeds it showed last, is on the list: a
    /// feed moved out keeps the page (its name, "Nothing in this folder
    /// yet."), a dashboard or profile switch taking the list closes it.
    private var isListed: Bool {
        model.listsFolder(folderID, shown: shown)
    }

    var body: some View {
        let folder = self.folder
        List {
            if let folder {
                ForEach(folder.rows) { row in
                    V2FeedLink(appState: appState, model: model, row: row, settings: $settings)
                }
                .listRowBackground(Color.primary.opacity(0.04))
            } else {
                Text("Nothing in this folder yet.")
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .refreshable { await appState.refreshFeeds() }
        // The name the folder had last, once its last feed has left it.
        .navigationTitle(Text(verbatim: folder?.name ?? name))
        .navigationBarTitleDisplayMode(.inline)
        // Initial too: a reload between the tap and the first showing
        // moves the seed on to the folder as the list has it now.
        .onChange(of: folder?.name, initial: true) { _, new in if let new { name = new } }
        .onChange(of: folder?.rows, initial: true) { _, rows in if let rows { shown = rows } }
        // Initial too: a feed or folder gone in the tick before the page
        // first showed closes it, rather than leaving it over the new list.
        .onChange(of: isListed, initial: true) { _, listed in
            if !listed { dismiss() }
        }
        .sheet(item: $settings) { row in
            V2FeedSettingsSheet(appState: appState, model: model, row: row)
        }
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
    @Environment(\.dismiss) private var dismiss

    /// What's been read, newest first, across the stores.
    @State private var loaded: [FeedReportRow] = []
    /// Each store's next page; a store missing has no more.
    @State private var cursors: [FeedSource: String] = [:]
    @State private var phase: FeedsListModel.Phase = .idle
    @State private var severity: FeedSeverity?
    @State private var unreadOnly = false
    @State private var loadingMore = false
    /// The last next page failed; a Try Again row asks for it again.
    @State private var moreFailed = false
    @State private var settings: FeedRow?
    @State private var generation = 0
    /// Read states shown while a read was on its way (a report opened from a
    /// push, a swipe and its rollback): the read's copies take them.
    @State private var shownDuringLoad: [(row: FeedReportRow, read: Bool)] = []
    /// The read the rows on screen answer (the dashboard and filters) and
    /// each store's next page as the last finished read (and Load More
    /// since) left it: a store whose read fails keeps its rows and next page
    /// only for the same read, never another filter's or dashboard's, and
    /// `cursors` empties while a read is on its way, so a second read
    /// starting meanwhile still keeps a failed store's.
    @State private var kept = FeedReportsReread.Kept()

    /// The feed as the list has it now (a rename shows at once).
    private var feedRow: FeedRow? {
        guard case .feed(let row) = scope else { return nil }
        return model.rows.first { $0.id == row.id } ?? row
    }

    /// A feed's page belongs to the list it was opened from: a dashboard or
    /// profile switch (its list goes), or the feed deleted, closes it rather
    /// than reading a feed id from a store that never held it. All unread
    /// stays, and reads the stores in use now.
    private var isListed: Bool {
        guard case .feed(let row) = scope else { return true }
        return model.lists(row)
    }

    private var title: String {
        feedRow?.feed.name ?? AppLocalization.string("All unread")
    }

    /// What the list shows (FeedReportsReread.shown), by the next pages
    /// the rows on screen came with.
    private var reports: [FeedReportRow] {
        FeedReportsReread.shown(loaded, paged: kept.cursors.keys)
    }

    private struct Reading: Equatable {
        /// The dashboard and filters, as a read's kept rows are keyed, so a
        /// filter added to one reaches the other.
        let key: FeedReportsReread.Key
        /// Each feed's newest report the counts know of where this page
        /// reads: one filed while the page is open (its push refreshes the
        /// counts), on any host whatever its clock, or the counts' first read
        /// after a switch, reads the page again. Marking one read doesn't.
        let latest: [String: Date]
    }

    private var readingKey: FeedReportsReread.Key {
        FeedReportsReread.Key(dashboard: appState.activeDashboardID, severity: severity, unreadOnly: unreadOnly)
    }

    /// A row kept from a store whose read failed that All unread no longer
    /// shows: its feed muted since.
    private func mutedSince(_ row: FeedReportRow) -> Bool {
        guard scope == .allUnread else { return false }
        return model.rows.contains { $0.source == row.source && $0.feed.id == row.report.feedID && $0.feed.muted }
    }

    private var latest: [String: Date] {
        let rows = feedRow.map { row in model.rows.filter { $0.id == row.id } } ?? model.rows.filter { !$0.feed.muted }
        return Dictionary(rows.compactMap { row in row.feed.latestAt.map { (row.id, $0) } }, uniquingKeysWith: { max($0, $1) })
    }

    var body: some View {
        content
            .navigationTitle(Text(verbatim: title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { menu }
            }
            .task(id: Reading(key: readingKey, latest: latest)) {
                await load()
            }
            .onChange(of: isListed, initial: true) { _, listed in
                if !listed { dismiss() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .conduitFeedReportRead)) { note in
                guard let other = note.object as? FeedReportRow, let read = note.userInfo?["read"] as? Bool else { return }
                for index in loaded.indices where loaded[index].isSameReport(as: other) { loaded[index].report.read = read }
                shownDuringLoad.append((other, read))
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
            } actions: {
                Button(AppLocalization.string("Refresh")) { Task { await refresh() } }
            }
        } else {
            List {
                ForEach(reports) { row in
                    NavigationLink {
                        V2FeedReportView(appState: appState, row: row)
                    } label: {
                        V2FeedReportLabel(row: row, showsFeed: scope == .allUnread)
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        Button {
                            setRead(row, !row.report.read)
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
                } else if moreFailed, !kept.cursors.isEmpty {
                    // A next page that failed: its cursor waits for this.
                    Button(AppLocalization.string("Try Again")) { Task { await loadMore() } }
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .refreshable { await refresh() }
        }
    }

    /// Pull to refresh, or the empty page's Refresh. All unread reads the
    /// stores the counts name: a store whose feeds were all read may have
    /// new ones.
    private func refresh() async {
        if feedRow == nil { await appState.refreshFeeds() }
        await load()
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

    /// One page from a store: the feed's, or every unmuted feed's unread.
    private func readPage(_ source: FeedSource, before: String?) async throws -> FeedReportsPage {
        try await appState.feedsClient(for: source).reports(
            feed: feedRow?.feed.id, unread: scope == .allUnread || unreadOnly, severity: severity,
            unmuted: feedRow == nil, before: before)
    }

    private func load() async {
        generation += 1
        let reading = generation
        // Closing with its list: nothing read from the store in use now.
        guard isListed else { return }
        let key = readingKey
        // The cursors were the last read's (another filter's, maybe): no next
        // page until this read brings its own, or keeps a failed store's.
        // The Try Again row stays for the rows still shown until this read
        // finishes (`finish` says whether it still stands).
        cursors = [:]
        shownDuringLoad = []
        if loaded.isEmpty { phase = .loading }
        var answers: [FeedReportsReread.Answer] = []
        var failure: Error?
        for source in sources {
            // The dashboard it's read from, as the read starts.
            let dashboard = source.dashboardID ?? appState.activeDashboardID
            do {
                let page = try await readPage(source, before: nil)
                guard reading == generation else { return }
                answers.append(.read(source, page.reports.map { FeedReportRow(source: source, report: $0, dashboard: dashboard) }, next: page.next))
            } catch {
                guard reading == generation, !(error is CancellationError) else { return }
                failure = failure ?? error
                answers.append(.failed(source))
            }
        }
        guard reading == generation else { return }
        let reread = kept.finish(key, shown: loaded, answers: answers, dropsKept: mutedSince)
        var read = reread.rows
        let nextCursors = reread.cursors
        for (other, shownRead) in shownDuringLoad {
            for index in read.indices where read[index].isSameReport(as: other) { read[index].report.read = shownRead }
        }
        // Kept for a next page: one shown for a report on it stands there too.
        loaded = read.sorted { $0.report.at > $1.report.at }
        cursors = nextCursors
        // A kept next page whose Load More failed offers Try Again again.
        moreFailed = reread.moreFailed
        phase = failure.map { .failed(FeedsListModel.describe($0)) } ?? .loaded
        if let failure, !loaded.isEmpty {
            appState.showNotice(FeedsListModel.describe(failure), systemImage: "exclamationmark.triangle.fill")
        }
    }

    /// The next page of each store whose oldest report read is the list's
    /// floor, and of each with no row shown; a failed page keeps its cursor
    /// for the next try.
    private func loadMore() async {
        guard !loadingMore, !cursors.isEmpty, isListed else { return }
        let reading = generation
        let sources = FeedReportsReread.storesToPage(loaded, cursors: cursors)
        guard !sources.isEmpty else { return }
        loadingMore = true
        moreFailed = false
        defer { loadingMore = false }
        for source in sources {
            guard let cursor = cursors[source] else { continue }
            let dashboard = source.dashboardID ?? appState.activeDashboardID
            do {
                let page = try await readPage(source, before: cursor)
                guard reading == generation else { return }
                let have = Set(loaded.map(\.id))
                var more = page.reports.map { FeedReportRow(source: source, report: $0, dashboard: dashboard) }
                    .filter { !have.contains($0.id) }
                // A read shown while the page was on its way stands over its copy.
                for (other, shownRead) in shownDuringLoad {
                    for index in more.indices where more[index].isSameReport(as: other) { more[index].report.read = shownRead }
                }
                loaded = (loaded + more).sorted { $0.report.at > $1.report.at }
                cursors[source] = page.next
                kept.pageRead(source, next: page.next)
            } catch {
                guard reading == generation, !(error is CancellationError) else { return }
                moreFailed = true
                kept.pageFailed(source)
                appState.showNotice(FeedsListModel.describe(error), systemImage: "exclamationmark.triangle.fill")
                return
            }
        }
    }

    /// A swipe: shows the report read or unread at once, sends it, and
    /// reads the counts again. An unread-only list keeps a report read here
    /// until it's read again, as Mail does.
    private func setRead(_ row: FeedReportRow, _ read: Bool) {
        Self.show(row, read: read)
        Haptics.selection()
        Task {
            do {
                try await appState.feedsClient(for: row).mark([row.report.id], read: read)
            } catch {
                Self.show(row, read: !read)
                appState.showNotice(AppLocalization.string("Couldn't update the read state."),
                                    systemImage: "exclamationmark.triangle.fill")
            }
            await appState.refreshFeeds()
        }
    }

    /// A swipe's read state, shown here and on every list showing it.
    private static func show(_ row: FeedReportRow, read: Bool) {
        NotificationCenter.default.post(name: .conduitFeedReportRead, object: row, userInfo: ["read": read])
    }

    /// Marks read what this page shows, up to its newest report per store
    /// as the tap saw it: one filed since stays unread, and All unread
    /// leaves muted feeds be. Each store's client is made at the tap, so a
    /// dashboard switch meanwhile stops the rest rather than reaching the
    /// new one.
    private func markAllRead() async {
        Haptics.selection()
        let shown = reports
        let feed = feedRow?.feed.id
        // The page its marks were sent from: another dashboard's page since
        // (a switch while they went) shares no rows with these marks.
        let markedOn = FeedReportsReread.MarkedPage(key: readingKey, reading: generation)
        let marks = Dictionary(grouping: shown, by: \.source).compactMap { source, rows -> (FeedSource, FeedsClient, Date)? in
            guard let first = rows.first, let newest = rows.map(\.report.at).max() else { return nil }
            return (source, appState.feedsClient(for: first), newest)
        }
        var failed = false
        var marked: [(source: FeedSource, upTo: Date)] = []
        for (source, client, newest) in marks {
            do {
                try await client.readAll(feed: feed, upTo: newest, unmuted: feed == nil)
                marked.append((source, newest))
            } catch {
                failed = true
            }
        }
        // On the rows shown first: a store whose read fails next keeps them,
        // read as marked rather than as they were.
        if FeedReportsReread.MarkedPage(key: readingKey, reading: generation) == markedOn {
            loaded = FeedReportsReread.applyingMarks(marked, feed: feed, to: loaded)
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
                // Its own line, so a long feed name never cuts it off.
                if let filedBy = report.filedBy {
                    Text(verbatim: filedBy)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                let preview = FeedReport.rowPreview(report.shownBody)
                if !preview.isEmpty {
                    Text(verbatim: preview)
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

extension Notification.Name {
    /// A report shown read or unread (opened, Mark as Read/Unread, a swipe
    /// or its rollback), from a page or a tapped push's sheet: every list
    /// showing it follows, and a read on its way keeps it.
    /// `object` is the FeedReportRow itself (a push's names its profile in
    /// lowercase); userInfo["read"] the Bool.
    static let conduitFeedReportRead = Notification.Name("conduit.feedReportRead")
}

extension FeedReportRow {
    /// The same report as `other`, however each was read: its id, its
    /// profile (any casing) and the dashboard it was read on.
    func isSameReport(as other: FeedReportRow) -> Bool {
        report.id == other.report.id
            && AppState.profilesMatch(source.profile, other.source.profile)
            && (dashboard ?? source.dashboardID) == (other.dashboard ?? other.source.dashboardID)
    }
}

/// One report as its sender wrote it. Opening it marks it read.
struct V2FeedReportView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let appState: AppState
    @State private var row: FeedReportRow
    /// In a sheet over the app (a tapped push): a Done button.
    let inSheet: Bool
    @State private var asking = false

    init(appState: AppState, row: FeedReportRow, inSheet: Bool = false) {
        self.appState = appState
        _row = State(initialValue: row)
        self.inSheet = inSheet
    }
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
                Text(verbatim: [report.feedName, row.source.label, report.filedBy].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                if !report.shownBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Only the web, as the report's links: a sender's
                    // Markdown link never opens another app's scheme.
                    if let drawn = FeedReport.drawnBody(report.shownBody) {
                        MarkdownText(source: drawn)
                            // Diagrams and formulas as their source: their pages load scripts.
                            .environment(\.markupDrawsInPlace, false)
                            .environment(\.openURL, OpenURLAction { [openURL] url in
                                guard FeedReport.opensOnTap(url) else { return .discarded }
                                openURL(url)
                                return .handled
                            })
                    } else {
                        // A body the parser would still draw fetching shows as written.
                        Text(verbatim: report.shownBody)
                            .textSelection(.enabled)
                    }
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
                    // It stays open until the new chat has its words (the
                    // sheet closes itself then); a refusal says why.
                    asking = true
                    Task {
                        await appState.askHermes(about: asked)
                        asking = false
                    }
                } label: {
                    Label(AppLocalization.string("Ask Hermes"), systemImage: "bubble.left.and.text.bubble.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(asking)
                .padding(.top, 8)
                .accessibilityIdentifier("feed.report.ask")
            }
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(Text(verbatim: report.feedName))
        .navigationBarTitleDisplayMode(.inline)
        // The Read Aloud player (and a minimised call), as under the list
        // this page was pushed from; a sheet covers the screen's own.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                FeedReportReadAloudError(appState: appState,
                                         controller: appState.messageReadAloudController,
                                         messageID: AppState.feedReadAloudID(row))
                if inSheet {
                    ReadAloudPlayerBar(controller: appState.messageReadAloudController)
                } else {
                    V2ListCallBar()
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                FeedReportReadAloudButton(appState: appState, row: row)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        mark(read: !row.report.read, asked: true)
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
            if !row.report.read { mark(read: true, asked: false) }
        }
    }

    /// Shows it at once wherever it's listed, then sends it; a refusal puts
    /// it back, and says so when the user asked (not for the read on open).
    private func mark(read: Bool, asked: Bool) {
        let was = row.report.read
        if asked { Haptics.selection() }
        show(read)
        Task {
            do {
                try await appState.feedsClient(for: row).mark([row.report.id], read: read)
            } catch {
                show(was)
                if asked {
                    appState.showNotice(AppLocalization.string("Couldn't update the read state."),
                                        systemImage: "exclamationmark.triangle.fill")
                }
            }
            await appState.refreshFeeds()
        }
    }

    private func show(_ read: Bool) {
        row.report.read = read
        NotificationCenter.default.post(name: .conduitFeedReportRead, object: row, userInfo: ["read": read])
    }
}

/// Reads the report aloud, as the button under a reply does. A view of its
/// own, so a call or a dropped connection redraws it and not the report.
private struct FeedReportReadAloudButton: View {
    @ObservedObject var appState: AppState
    let row: FeedReportRow

    var body: some View {
        ReadAloudControl(
            controller: appState.messageReadAloudController,
            messageID: AppState.feedReadAloudID(row),
            unavailable: appState.readAloudUnavailableReason != nil,
            isReport: true,
            font: .body,
            idleColor: .primary
        ) {
            appState.toggleReadAloud(feedReport: row)
        }
        .accessibilityIdentifier("feed.report.readAloud")
    }
}

/// Why the report couldn't be read, where its player was, until the next
/// try. Only a failure that comes while the page is open.
private struct FeedReportReadAloudError: View {
    let appState: AppState
    @ObservedObject var controller: MessageReadAloudController
    let messageID: String
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            if let failure {
                Label {
                    Text(verbatim: failure)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .scaledFont(.footnote)
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
            }
        }
        .onChange(of: controller.state) { _, state in
            guard case .failed(let id, let message) = state, id == messageID else {
                failure = nil
                return
            }
            failure = message
            AccessibilityNotification.Announcement(message).post()
        }
        .onAppear { appState.shownFeedReadAloudID = messageID }
        .onDisappear {
            if appState.shownFeedReadAloudID == messageID { appState.shownFeedReadAloudID = nil }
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
                V2FeedSettingsForm(appState: appState, model: model, row: row, listedAtOpen: false) { dismiss() }
                    .navigationBarBackButtonHidden()
            }
        }
    }

    private func create() async {
        saving = true
        defer { saving = false }
        failure = nil
        // The store picked, while the Inbox still reads it; else its first.
        let sources = appState.feedSources
        if !sources.contains(source), let first = sources.first { source = first }
        let dashboard = appState.activeDashboardID
        do {
            let feed = try await appState.feedsClient(for: source).create(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines), push: push)
            // Made on a dashboard since left: it's there, not in this list.
            guard appState.activeDashboardID == dashboard else { return }
            model.replace(feed, in: source, askedOn: dashboard)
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

    /// When these settings close under the list: the feed gone from it,
    /// or the list's dashboard no longer the one they opened on.
    @State private var listing: FeedSettingsListing
    @State private var name: String
    @State private var group: String
    @State private var keepDays: Int
    @State private var rotating = false
    @State private var deleting = false
    @State private var failure: String?
    @State private var saving = false

    init(appState: AppState, model: FeedsListModel, row: FeedRow, listedAtOpen: Bool = true, close: @escaping () -> Void) {
        self.appState = appState
        _model = ObservedObject(wrappedValue: model)
        self.row = row
        self.close = close
        _listing = State(initialValue: FeedSettingsListing(
            listedOnce: listedAtOpen,
            openedOn: model.dashboard ?? appState.activeDashboardID,
            openedAtLeaves: model.leaves
        ))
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

    private var isListed: Bool {
        model.lists(row)
    }

    private var address: String? {
        guard let path = feed.path, let listener else { return nil }
        return FeedsClient.address(path: path, listener: listener, dashboardURL: appState.feedDashboardURL(for: row.source))
    }

    var body: some View {
        Form {
            Section {
                // Held while a change is sent, so Done never closes over an edit made meanwhile.
                TextField(AppLocalization.string("Name"), text: $name)
                    .onSubmit { saveText() }
                    .disabled(saving)
                // Feeds that share a folder are listed together; a name in
                // use on any store the Inbox reads is a tap away.
                HStack {
                    TextField(AppLocalization.string("Folder"), text: $group, prompt: Text(AppLocalization.string("None")))
                        .onSubmit { saveText() }
                    let folders = FeedsListModel.folderNames(model.rows)
                    if !folders.isEmpty {
                        Menu {
                            Button(AppLocalization.string("None")) { pickFolder("") }
                            ForEach(folders, id: \.self) { folder in
                                Button(folder) { pickFolder(folder) }
                            }
                        } label: {
                            Image(systemName: "folder")
                        }
                        .accessibilityLabel(AppLocalization.string("Choose Folder"))
                    }
                }
                .disabled(saving)
                Toggle(AppLocalization.string("Pinned"), isOn: Binding(get: { feed.pinned }, set: { save(["pinned": $0]) }))
                    .disabled(saving)
                Toggle(AppLocalization.string("Muted"), isOn: Binding(get: { feed.muted }, set: { save(["muted": $0]) }))
                    .disabled(saving)
            } footer: {
                Text(AppLocalization.string("A muted feed sends no notifications and stays out of All unread."))
            }
            // Only where the feed's plugin keeps the choice.
            if let inboxDot = feed.inboxDot {
                inboxDotSection(inboxDot)
            }
            Section {
                Picker(AppLocalization.string("Notifications"), selection: Binding(get: { feed.push }, set: { save(["push": $0.rawValue]) })) {
                    ForEach(FeedPush.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(saving)
                Stepper(value: $keepDays, in: 1...365) {
                    LabeledContent(AppLocalization.string("Keep reports"), value: Self.days(keepDays))
                } onEditingChanged: { editing in
                    if !editing, keepDays != feed.keepDays { save(["keep_days": keepDays]) }
                }
                .disabled(saving)
            } footer: {
                Text(AppLocalization.string("A critical report notifies on Badge only too."))
            }
            // Only where the feed's plugin can file Hermes' own reports.
            if let hermesReports = feed.hermesReports {
                hermesReportsSection(hermesReports)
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
            .disabled(saving)
            if let failure {
                Section {
                    Text(verbatim: failure)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(Text(verbatim: feed.name))
        .navigationBarTitleDisplayMode(.inline)
        // A dashboard or profile switch (its list goes), or the feed deleted
        // elsewhere: these settings are no longer the list's. Initial too,
        // for a feed tapped on the list that went before the form first
        // showed; New Feed's settings wait for the list to read the feed,
        // but not past a dashboard switch.
        .onChange(of: FeedSettingsListing.Seen(listed: isListed, dashboard: model.dashboard, leaves: model.leaves), initial: true) { _, seen in
            if listing.closes(seen) { close() }
        }
        // As the host has it now: Hermes may have been let file, or stopped,
        // in a chat since the last read.
        .task { await appState.refreshFeeds() }
        .onChange(of: feed.name) { old, new in name = FeedSettingsDraft.following(name, from: old, to: new) }
        .onChange(of: feed.group) { old, new in group = FeedSettingsDraft.following(group, from: old, to: new) }
        .onChange(of: feed.keepDays) { old, new in keepDays = FeedSettingsDraft.following(keepDays, from: old, to: new) }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                // It closes once the host took the name and group; a
                // refusal (a name another feed has) stays to be fixed.
                Button(AppLocalization.string("Done")) {
                    Task {
                        if await commitText() { close() }
                    }
                }
                .disabled(saving)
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

    private func inboxDotSection(_ chosen: FeedInboxDot) -> some View {
        Section {
            Picker(AppLocalization.string("Inbox dot"), selection: Binding(get: { chosen }, set: { save(["inbox_dot": $0.rawValue]) })) {
                ForEach(FeedInboxDot.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .disabled(saving)
            .accessibilityIdentifier("feed.settings.inboxDot")
        } footer: {
            Text(AppLocalization.string("Which unread reports light the dot on Inbox. The feed's own count and its notifications don't change."))
        }
    }

    private func hermesReportsSection(_ allowed: Bool) -> some View {
        Section {
            Toggle(AppLocalization.string("Let Hermes file reports"),
                   isOn: Binding(get: { allowed }, set: { save(["hermes_reports": $0]) }))
                .disabled(saving)
                .accessibilityIdentifier("feed.settings.hermesReports")
        } footer: {
            Text(AppLocalization.string("Hermes can add its own reports to this feed without asking each time, from chats and scheduled jobs. Turn this off to stop it."))
        }
    }

    @ViewBuilder
    private func listenerSection(_ listener: FeedListener) -> some View {
        Section {
            Toggle(AppLocalization.string("Take reports"),
                   isOn: Binding(get: { listener.enabled }, set: { saveListener(enabled: $0) }))
                .disabled(saving)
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
            .disabled(saving)
        } header: {
            Text(AppLocalization.string("Listener"))
        } footer: {
            Text(AppLocalization.string("One listener on the Hermes host takes every feed's reports. Only the host's owner can change it."))
        }
    }

    /// Sends a changed name (never an empty one) or group; true when
    /// there was nothing to send or the host took it.
    @discardableResult
    private func commitText() async -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedGroup = group.trimmingCharacters(in: .whitespacesAndNewlines)
        var changes: [String: Any] = [:]
        if !trimmedName.isEmpty, trimmedName != feed.name { changes["name"] = trimmedName }
        if trimmedGroup != feed.group { changes["group"] = trimmedGroup }
        guard !changes.isEmpty else { return true }
        return await send(changes)
    }

    private func saveText() {
        Task { await commitText() }
    }

    /// A folder picked from the ones in use (or none): sent at once, as a typed one is on Return.
    private func pickFolder(_ folder: String) {
        group = folder
        saveText()
    }

    private func save(_ changes: [String: Any]) {
        Task { await send(changes) }
    }

    /// One change at a time: every control that sends one is held until
    /// it settles, so Done never closes over a change still on its way.
    @discardableResult
    private func send(_ changes: [String: Any]) async -> Bool {
        guard !saving else { return false }
        failure = nil
        saving = true
        defer { saving = false }
        let dashboard = appState.activeDashboardID
        do {
            let updated = try await appState.feedsClient(for: row.source).update(row.feed.id, changes)
            model.replace(updated, in: row.source, askedOn: dashboard)
            return true
        } catch {
            failure = FeedsListModel.describe(error)
            // Unanswered, the host may still have taken it: shown as it is there.
            Task { await appState.refreshFeeds() }
            return false
        }
    }

    private func rotate(keepOld: Bool) {
        guard !saving else { return }
        failure = nil
        saving = true
        let dashboard = appState.activeDashboardID
        Task {
            defer { saving = false }
            do {
                let updated = try await appState.feedsClient(for: row.source).rotate(row.feed.id, keepOld: keepOld)
                model.replace(updated, in: row.source, askedOn: dashboard)
            } catch {
                failure = FeedsListModel.describe(error)
            }
        }
    }

    private func delete() {
        guard !saving else { return }
        failure = nil
        saving = true
        let dashboard = appState.activeDashboardID
        Task {
            defer { saving = false }
            do {
                try await appState.feedsClient(for: row.source).delete(row.feed.id)
                model.remove(row.feed.id, in: row.source, askedOn: dashboard)
                close()
                await appState.refreshFeeds()
            } catch FeedsClient.Failure.gone {
                model.remove(row.feed.id, in: row.source, askedOn: dashboard)
                close()
            } catch {
                failure = FeedsListModel.describe(error)
            }
        }
    }

    private func saveListener(enabled: Bool? = nil, bind: String? = nil) {
        guard !saving else { return }
        saving = true
        failure = nil
        let dashboard = appState.activeDashboardID
        Task {
            defer { saving = false }
            do {
                // What the host took shows at once, while the list is still
                // that dashboard's; the read after it brings the feeds' new
                // addresses.
                let taken = try await appState.feedsClient(for: row.source).saveListener(enabled: enabled, bind: bind)
                guard appState.activeDashboardID == dashboard else { return }
                model.setListener(taken, for: row.source, askedOn: dashboard)
                await appState.refreshFeeds()
            } catch {
                failure = FeedsListModel.describe(error)
            }
        }
    }
}
