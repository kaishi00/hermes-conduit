//
//  V2InboxPage.swift
//  Conduit
//
//  Hermes scheduled-job Inbox (`cron/inbox.py`, `gateway/session_inbox.py`):
//  newest-first list of scheduled-job runs delivered with `--deliver inbox`,
//  with backend-authoritative unread state shared across Hermes Desktop, Web,
//  and Conduit. Tapping a row opens the run session and marks it read; replying
//  to a finished run converts it into an interactive chat on the server.
//

import SwiftUI

/// Bots Home shortcut pill or Sessions top-bar icon for the Hermes Inbox,
/// with an accent dot while unread results exist.
struct V2InboxButton: View {
    @EnvironmentObject private var appState: AppState
    /// Bots Home's shortcut: a named pill beside Pulse and Artifacts rather
    /// than the Sessions bar's capsule icon (`V2ShortcutPill`).
    var named = false

    var body: some View {
        NavigationLink(value: V2Route.inbox) {
            if named {
                V2ShortcutPill(
                    systemImage: "tray.full",
                    title: AppLocalization.string("Inbox"),
                    tint: Color.conduitAccent,
                    dot: appState.inboxHasUnread
                )
            } else {
                V2CapsuleIcon(
                    systemImage: "tray.full",
                    dot: appState.inboxHasUnread ? Color.conduitAccent : nil
                )
            }
        }
        .buttonStyle(PressableButtonStyle())
        .simultaneousGesture(TapGesture().onEnded { Haptics.selection() })
        .accessibilityLabel(
            appState.inboxUnreadTotal > 0
                ? AppLocalization.string("Inbox, \(appState.inboxUnreadTotal) unread")
                : AppLocalization.string("Inbox")
        )
        .accessibilityIdentifier(named ? "bots.inbox" : "chats.inbox")
        .macTooltip(AppLocalization.string("Inbox"))
    }
}

/// Keeps the active dashboard and profile's Hermes Inbox fresh in the
/// background (on connect, profile/dashboard switch, foreground return, and
/// a slow backstop poll when the server doesn't push `sessions.changed`).
/// Mounted by the shell so hiding the Sessions bar icon never stops the badge
/// or tab availability from updating.
struct HermesInboxReader: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase

    private struct RefreshKey: Equatable {
        let dashboard: UUID?
        let profile: String
        let connected: Bool
        let active: Bool
        /// The stores Inbox feeds are read from: a plugin that starts
        /// keeping feeds, or All turned on, reads them at once.
        let feeds: [FeedSource]
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .task(id: RefreshKey(
                dashboard: appState.activeDashboardID,
                profile: appState.activeProfile,
                connected: appState.isConnected,
                active: scenePhase == .active,
                feeds: appState.feedSources
            )) {
                guard scenePhase == .active, appState.isConnected else { return }
                // An older gateway answered `-32601`: foregrounding is not a
                // reason to ask again.
                if !appState.isHermesInboxUnsupported {
                    await appState.refreshHermesInbox()
                }
                await appState.refreshFeeds()
                while !Task.isCancelled {
                    // Older gateways without `change_events` poll every 60 s;
                    // gateways pushing `sessions.changed` refresh on demand.
                    let interval: UInt64 = appState.client?.sendsChangeEvents == true ? 300 : 60
                    try? await Task.sleep(for: .seconds(interval))
                    guard !Task.isCancelled, scenePhase == .active, appState.isConnected else { break }
                    // Keep asking while the feature is unconfirmed too, so a
                    // first load that failed can still discover a server that
                    // has it. An older gateway's `-32601` answer stops it.
                    if !appState.isHermesInboxUnsupported {
                        await appState.refreshHermesInbox()
                    }
                    // Feeds push no change events: their push, or this, reads them.
                    await appState.refreshFeeds()
                }
            }
    }
}

/// Inbox, mounted behind `.equatable()` and `V2HeldPage`, as Pulse and Artifacts are.
struct V2InboxPageGate: View, Equatable {
    @IdentityEquatable var appState: AppState
    var root = true
    /// Only the scheduled jobs' runs, pushed from the feeds mailbox.
    var jobsOnly = false

    var body: some View {
        V2HeldPage(appState: appState, root: root) {
            V2InboxPage(jobsOnly: jobsOnly)
        }
    }
}

/// The Hermes scheduled-job Inbox page (tab root or pushed from Bots Home / Sessions bar).
/// Once a feed exists it's a mailbox (V2FeedsMailbox), and the jobs' runs
/// open from its Scheduled jobs row (`jobsOnly`).
struct V2InboxPage: View {
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @State private var refreshing = false
    @State private var creatingFeed = false
    /// Only the scheduled jobs' runs, pushed from the mailbox.
    var jobsOnly = false

    private var items: [HermesInboxItem] { appState.inboxItems }
    private var loaded: Bool { appState.inboxLoaded }
    private var loadError: String? { appState.inboxLoadError }

    var body: some View {
        ZStack {
            V2Backdrop(drifts: false)
            content
        }
        .navigationTitle(Text(jobsOnly ? AppLocalization.string("Scheduled jobs") : AppLocalization.string("Inbox")))
        .navigationBarTitleDisplayMode(jobsOnly ? .inline : .large)
        .toolbar {
            if !jobsOnly, appState.offersFeeds {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.selection()
                        creatingFeed = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(AppLocalization.string("New Feed"))
                    .accessibilityIdentifier("inbox.feeds.new")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.selection()
                    Task { await refresh() }
                } label: {
                    if refreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(refreshing || !appState.isConnected)
                .accessibilityLabel(AppLocalization.string("Refresh"))
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            V2ListCallBar()
        }
        .task(id: appState.hermesInboxScopeKey) {
            await appState.refreshHermesInbox()
        }
        .sheet(isPresented: $creatingFeed) {
            V2FeedCreateSheet(appState: appState, model: appState.feedsList)
        }
    }

    @ViewBuilder
    private var content: some View {
        if jobsOnly {
            jobs
        } else {
            V2InboxFeedsGate(appState: appState, model: appState.feedsList) { jobs }
        }
    }

    @ViewBuilder
    private var jobs: some View {
        if appState.isHermesInboxUnsupported, appState.offersFeeds, !jobsOnly {
            VStack(spacing: 10) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .scaledFont(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(AppLocalization.string("No feeds yet"))
                    .scaledFont(.headline)
                Text(AppLocalization.string("Give a script or a service a feed and its reports land here, each read on its own."))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                Button(AppLocalization.string("New Feed")) { creatingFeed = true }
                    .buttonStyle(.bordered)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if appState.isHermesInboxUnsupported {
            VStack(spacing: 14) {
                Image(systemName: "tray")
                    .scaledFont(.title2)
                    .foregroundStyle(.secondary)
                Text(AppLocalization.string("This Hermes doesn't have an Inbox."))
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !loaded, let loadError {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .scaledFont(.title2)
                    .foregroundStyle(.secondary)
                Text(loadError)
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(AppLocalization.string("Retry")) {
                    Haptics.selection()
                    Task { await refresh() }
                }
                .buttonStyle(.bordered)
                .disabled(refreshing)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !loaded {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            VStack(spacing: 0) {
                refreshBanner
                VStack(spacing: 10) {
                    Image(systemName: "tray")
                        .scaledFont(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(AppLocalization.string("Inbox is empty"))
                        .scaledFont(.headline)
                    Text(AppLocalization.string("Scheduled jobs that deliver to Inbox appear here so you can catch up without cluttering Bot Chat."))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    if appState.offersFeeds, !jobsOnly {
                        Text(AppLocalization.string("Your own scripts and services can post here too: tap + to give one a feed."))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                            .padding(.top, 4)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            VStack(spacing: 0) {
                refreshBanner
                List {
                    ForEach(items) { item in
                        V2InboxRow(item: item) {
                            Haptics.selection()
                            appState.openHermesInboxItem(item)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(.primary.opacity(0.08))
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                toggleRead(item)
                            } label: {
                                Label(
                                    item.unread
                                        ? AppLocalization.string("Mark as Read")
                                        : AppLocalization.string("Mark as Unread"),
                                    systemImage: item.unread ? "envelope.open" : "envelope.badge"
                                )
                            }
                            .tint(.conduitAccent)
                        }
                        .contextMenu {
                            Button {
                                Haptics.selection()
                                appState.openHermesInboxItem(item)
                            } label: {
                                Label(AppLocalization.string("Open"), systemImage: "bubble.left")
                            }
                            Button {
                                toggleRead(item)
                            } label: {
                                Label(
                                    item.unread
                                        ? AppLocalization.string("Mark as Read")
                                        : AppLocalization.string("Mark as Unread"),
                                    systemImage: item.unread ? "envelope.open" : "envelope.badge"
                                )
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .refreshable {
                    await refresh()
                }
            }
        }
    }

    /// Why the last refresh failed, over the rows it kept (empty or not).
    @ViewBuilder
    private var refreshBanner: some View {
        if let refreshError = appState.inboxRefreshError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(refreshError)
                    .scaledFont(.footnote)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Marks the row read or unread. A rollback (the RPC failed, or the
    /// connection went) says why over the list; a row that was already in the
    /// desired state, or a page that belongs to another scope, says nothing.
    private func toggleRead(_ item: HermesInboxItem) {
        Haptics.selection()
        let scope = appState.hermesInboxScopeKey
        Task {
            let outcome = await appState.markHermesInboxItemRead(item.sessionID, read: item.unread)
            guard scope == appState.hermesInboxScopeKey else { return }
            if outcome == .failed {
                appState.showNotice(
                    AppLocalization.string("Couldn't update the read state."),
                    systemImage: "exclamationmark.triangle.fill"
                )
            }
        }
    }

    /// The whole Inbox reads its feeds again too; Scheduled jobs' own
    /// page only its runs.
    private func refresh() async {
        refreshing = true
        defer { refreshing = false }
        if !jobsOnly { await appState.refreshFeeds() }
        await appState.refreshHermesInbox()
    }
}

private struct V2InboxRow: View {
    let item: HermesInboxItem
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(item.unread ? Color.conduitAccent : Color.clear)
                    .frame(width: 8, height: 8)
                    .padding(.top, 6)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(item.displayName)
                            .scaledFont(.subheadline.weight(item.unread ? .semibold : .medium))
                            .foregroundStyle(item.unread ? .primary : .secondary)
                            .lineLimit(1)

                        if item.running {
                            Text(AppLocalization.string("Running"))
                                .scaledFont(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.18), in: Capsule())
                                .foregroundStyle(.orange)
                        }

                        Spacer(minLength: 8)

                        if item.deliveredAt.timeIntervalSince1970 > 0 {
                            Text(item.deliveredAt, format: .relative(presentation: .named))
                                .scaledFont(.caption2)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                    }

                    Text(item.trimmedPreview.isEmpty ? AppLocalization.string("No preview") : item.trimmedPreview)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(
            item.unread
                ? AppLocalization.string("Unread")
                : AppLocalization.string("Read")
        )
        .accessibilityIdentifier("inbox.row.\(item.sessionID)")
    }
}
