import SwiftUI
import UIKit
import WidgetKit

/// A failed later read must not suppress a successful earlier one. Only
/// completed publications and confirmed removals advance the cutoff.
struct LivePagesWidgetReads {
    private var issued: UInt64 = 0
    private var cutoff: UInt64 = 0
    private var deletedThrough: [WidgetWorkspaceID: UInt64] = [:]

    mutating func begin() -> UInt64 {
        issued += 1
        return issued
    }

    /// Whether a read may publish, without advancing the cutoff: a write
    /// that then fails leaves overlapping reads free to publish.
    func admits(_ ticket: UInt64, for workspace: WidgetWorkspaceID) -> Bool {
        ticket > cutoff && ticket <= issued && ticket > (deletedThrough[workspace] ?? 0)
    }

    mutating func accept(_ ticket: UInt64, for workspace: WidgetWorkspaceID) -> Bool {
        guard admits(ticket, for: workspace) else { return false }
        cutoff = ticket
        deletedThrough = deletedThrough.filter { $0.value > ticket }
        return true
    }

    mutating func invalidate(_ workspace: WidgetWorkspaceID) {
        if issued > cutoff { deletedThrough[workspace] = issued }
    }

    mutating func invalidateAll() {
        cutoff = issued
        deletedThrough.removeAll()
    }
}

extension AppState {
    var livePagesWorkspace: WidgetWorkspaceID? {
        guard let id = activeDashboardID, savedDashboardRegistry.dashboard(with: id) != nil else { return nil }
        return WidgetWorkspaceID(dashboardID: id, profile: activeProfile)
    }

    static let livePagesWidgetRevokedKey = "livePagesWidget.revokedDashboards"
    static let livePagesWidgetHostsKey = "livePagesWidget.hosts"

    /// How many times the dashboard has moved to another Hermes, which its
    /// pages' widget ids carry: none yet keeps the ids pins were made with
    /// before hosts were counted (issue 4964).
    func livePagesWidgetHost(for dashboardID: UUID) -> Int {
        (defaults.dictionary(forKey: Self.livePagesWidgetHostsKey)?[dashboardID.uuidString] as? Int) ?? 0
    }

    /// A move to another Hermes: its same-slug pages are other pages, so no
    /// pin made on the old host matches them.
    func noteLivePagesWidgetHostMoved(dashboardID: UUID) {
        var hosts = defaults.dictionary(forKey: Self.livePagesWidgetHostsKey) ?? [:]
        hosts[dashboardID.uuidString] = livePagesWidgetHost(for: dashboardID) + 1
        defaults.set(hosts, forKey: Self.livePagesWidgetHostsKey)
    }

    /// A removed dashboard's count goes with it.
    func forgetLivePagesWidgetHost(dashboardID: UUID) {
        guard var hosts = defaults.dictionary(forKey: Self.livePagesWidgetHostsKey),
              hosts.removeValue(forKey: dashboardID.uuidString) != nil else { return }
        if hosts.isEmpty {
            defaults.removeObject(forKey: Self.livePagesWidgetHostsKey)
        } else {
            defaults.set(hosts, forKey: Self.livePagesWidgetHostsKey)
        }
    }

    /// Whether the file's listing is the one the dashboard's host now would write.
    func isCurrentLivePagesListing(_ snapshot: LivePagesWidgetSnapshot, in workspace: WidgetWorkspaceID) -> Bool {
        snapshot.workspace == workspace && snapshot.host == livePagesWidgetHost(for: workspace.dashboardID)
    }

    var livePagesWidgetURL: URL? { livePagesWidgetURLOverride ?? LivePagesWidgetSnapshot.production }

    /// The dashboards whose listing has to leave the widget's file but
    /// couldn't yet, as the file couldn't be read or written then: a switch,
    /// sign-out, removal or move to another Hermes, or a confirmed delete
    /// whose rewrite failed. Kept across launches and retried until the file
    /// lets go of it (issue 4964).
    var livePagesWidgetRevoked: Set<UUID> {
        get {
            Set((defaults.stringArray(forKey: Self.livePagesWidgetRevokedKey) ?? []).compactMap(UUID.init(uuidString:)))
        }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.livePagesWidgetRevokedKey)
            } else {
                defaults.set(newValue.map(\.uuidString).sorted(), forKey: Self.livePagesWidgetRevokedKey)
            }
        }
    }

    /// Whether the file now holds the snapshot: written, or already the same.
    /// A failed write, or no App Group container to write to, answers false.
    @discardableResult
    func replaceLivePagesWidget(_ snapshot: LivePagesWidgetSnapshot?) -> Bool {
        guard let url = livePagesWidgetURL,
              let changed = try? LivePagesWidgetSnapshot.replace(snapshot, at: url) else { return false }
        // The file holds just this snapshot now, or none: no older listing is left in it.
        if !livePagesWidgetRevoked.isEmpty { livePagesWidgetRevoked = [] }
        if changed { WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.livePages) }
        return true
    }

    /// Takes the listing out of the file, or records that it still has to go.
    /// With no App Group container there's no file to hold a listing.
    private func revokeLivePagesWidget(dashboardID: UUID) {
        guard livePagesWidgetURL != nil else { return }
        if !replaceLivePagesWidget(nil) { livePagesWidgetRevoked.insert(dashboardID) }
    }

    /// A revoked listing goes once the file can be read and written again;
    /// another dashboard's written since, or none, ends the revocation.
    func retryLivePagesWidgetRevocations() {
        let revoked = livePagesWidgetRevoked
        guard !revoked.isEmpty else { return }
        guard let url = livePagesWidgetURL else {
            livePagesWidgetRevoked = []
            return
        }
        if case let .available(snapshot) = LivePagesWidgetSnapshot.readResult(from: url),
           !revoked.contains(snapshot.workspace.dashboardID) {
            livePagesWidgetRevoked = []
            return
        }
        // Still unreadable, or still the revoked listing: a failure keeps it recorded.
        replaceLivePagesWidget(nil)
    }

    // A timeline read during lock can fail even though the snapshot did
    // not change. Reload from disk on recovery, without needing the host.
    func reloadReadableLivePagesWidget() {
        retryLivePagesWidgetRevocations()
        guard !showLogin, let workspace = livePagesWorkspace,
              let snapshot = LivePagesWidgetSnapshot.read(from: livePagesWidgetURL),
              isCurrentLivePagesListing(snapshot, in: workspace) else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.livePages)
    }

    func removeLivePagesWidget(dashboardID: UUID) {
        if dashboardID == activeDashboardID { livePagesReads.invalidateAll() }
        // A file that can't be read may hold this dashboard's listing: it
        // goes too, and the next refresh writes the one in use again.
        if case let .available(snapshot) = LivePagesWidgetSnapshot.readResult(from: livePagesWidgetURL),
           snapshot.workspace.dashboardID != dashboardID { return }
        revokeLivePagesWidget(dashboardID: dashboardID)
    }

    func removeLivePageFromWidget(_ row: PageRow) {
        guard row.source.dashboardID == nil, let dashboard = activeDashboardID else { return }
        // Invalidate a read begun before the delete even if this is the
        // first refresh and no snapshot has been written yet.
        let owner = WidgetWorkspaceID(dashboardID: dashboard, profile: row.source.profile)
        livePagesReads.invalidate(owner)
        // A listing still revoked goes first, rather than be rewritten less
        // the page; one the retry couldn't take out isn't rewritten at all.
        retryLivePagesWidgetRevocations()
        if livePagesWidgetRevoked.contains(dashboard) {
            revokeLivePagesWidget(dashboardID: dashboard)
            return
        }
        switch LivePagesWidgetSnapshot.readResult(from: livePagesWidgetURL) {
        case let .available(snapshot):
            guard snapshot.workspace == owner else { return }
            // An earlier host's listing isn't rewritten: it goes whole, below.
            if snapshot.host == livePagesWidgetHost(for: dashboard),
               let updated = snapshot.removing(row.page.id, from: owner),
               replaceLivePagesWidget(updated) { return }
        case .unavailable:
            return
        case .accessDenied:
            break
        }
        // A rewrite that failed, or a file it couldn't read, mustn't leave the
        // page listed: the whole listing goes until the next refresh writes it.
        revokeLivePagesWidget(dashboardID: dashboard)
    }

    /// Also used by pull-to-refresh in the app. The widget follows just
    /// the current profile, never another store with the same page slug.
    func publishLivePages(_ pages: [PageSummary], for workspace: WidgetWorkspaceID, ticket: UInt64) {
        guard livePagesWidgetInstalled, workspace == livePagesWorkspace, supportsPages,
              !showLogin, isConnected, livePagesReads.admits(ticket, for: workspace) else { return }
        let host = livePagesWidgetHost(for: workspace.dashboardID)
        let rows = pages.prefix(100).map {
            LivePagesWidgetSnapshot.Page(workspace: workspace, host: host, slug: $0.id, title: $0.title,
                                         summary: $0.description, version: $0.current, updated: $0.updatedAt)
        }
        // Only a written snapshot counts as published.
        if replaceLivePagesWidget(LivePagesWidgetSnapshot(workspace: workspace, host: host, pages: rows)) {
            _ = livePagesReads.accept(ticket, for: workspace)
        }
    }

    /// No background credentials. Refresh on return, reconnect and workspace
    /// changes, only while the user has installed the widget.
    func refreshLivePagesWidget() async {
        retryLivePagesWidgetRevocations()
        let workspace = livePagesWorkspace
        if let workspace, let old = LivePagesWidgetSnapshot.read(from: livePagesWidgetURL),
           !isCurrentLivePagesListing(old, in: workspace) {
            revokeLivePagesWidget(dashboardID: old.workspace.dashboardID)
        }
        guard let workspace, workspace.isValid, !showLogin, isConnected, notifierPlugin.state != .unknown else { return }
        let visit = dashboardSwitchGeneration
        var kinds = livePagesWidgetInstalledOverride.map { $0 ? [ConduitWidgetKind.livePages] : Set<String>() }
        if kinds == nil { kinds = await installedWidgetKinds() }
        guard let installed = kinds?.contains(ConduitWidgetKind.livePages),
              !Task.isCancelled, visit == dashboardSwitchGeneration, workspace == livePagesWorkspace else { return }
        livePagesWidgetInstalled = installed
        guard installed, supportsPages else {
            revokeLivePagesWidget(dashboardID: workspace.dashboardID)
            return
        }
        let ticket = livePagesReads.begin()
        guard let pages = try? await pagesClient.list(), !Task.isCancelled, !showLogin,
              visit == dashboardSwitchGeneration else { return }
        publishLivePages(pages, for: workspace, ticket: ticket)
    }
}

extension PagesListModel {
    /// Publish a completed read, never a partial list during a dashboard
    /// switch or an optimistic delete the host might still refuse.
    func reloadPages(_ listed: [PageSource], in app: AppState) async {
        let visit = app.dashboardSwitchGeneration
        let owner = app.livePagesWorkspace
        let ticket = app.livePagesReads.begin()
        let receipt = await reloadWithReceipt(listed, client: app.pagesClient(for:))
        guard !Task.isCancelled, app.livePagesWidgetInstalled, visit == app.dashboardSwitchGeneration,
              let owner,
              let pages = widgetPages(for: owner.profile, after: receipt) else { return }
        app.publishLivePages(pages, for: owner, ticket: ticket)
    }
}

struct LivePagesWidgetHost: ViewModifier {
    @ObservedObject var appState: AppState
    @Environment(\.scenePhase) private var phase

    @State private var presented: LivePagesWidgetLink?
    @State private var tap: WaitingTap?

    private struct Reading: Equatable {
        let workspace: WidgetWorkspaceID?
        let active, connected, known, supported: Bool
    }

    /// Where a tap the connection gate is holding was made (issue 4974).
    struct WaitingTap: Equatable {
        var workspace: WidgetWorkspaceID?
        let signedIn: Bool

        /// Whether it still waits: not once the workspace on screen is
        /// another than the one it was made in, or there stops being one
        /// (one made before there was any takes the first), nor once the
        /// sign-in screen comes up after
        /// it was made signed in. A tap made on the sign-in screen waits for
        /// that sign-in.
        func stays(workspace now: WidgetWorkspaceID?, signInShown: Bool) -> Bool {
            if signInShown, signedIn { return false }
            return workspace == nil || workspace == now
        }
    }

    func body(content: Content) -> some View {
        let reading = Reading(workspace: appState.livePagesWorkspace, active: phase == .active,
                              connected: appState.isConnected && !appState.showLogin,
                              known: appState.notifierPlugin.state != .unknown, supported: appState.supportsPages)
        content
            .task(id: reading) {
                if reading.active { await appState.refreshLivePagesWidget() }
            }
            .onChange(of: phase, initial: true) { _, newPhase in
                if newPhase == .active { appState.reloadReadableLivePagesWidget() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                appState.reloadReadableLivePagesWidget()
            }
            // Gate new taps on a usable connection. A temporary outage
            // must not tear down the viewer or its local navigation.
            .onChange(of: appState.livePagesWidgetLink, initial: true) { _, link in
                tap = link.map { _ in WaitingTap(workspace: reading.workspace, signedIn: !appState.showLogin) }
                if link == nil || (reading.connected && reading.known) { presented = link }
            }
            .onChange(of: reading) { _, value in
                // A tap still held is for the workspace it was made in: one
                // that's gone drops it rather than open there later.
                // (A sheet already up doesn't stop a newer tap held behind it.)
                if appState.livePagesWidgetLink != nil, appState.livePagesWidgetLink != presented, var waiting = tap {
                    guard waiting.stays(workspace: value.workspace, signInShown: appState.showLogin) else {
                        appState.livePagesWidgetLink = nil
                        return
                    }
                    if waiting.workspace == nil { waiting.workspace = value.workspace }
                    tap = waiting
                }
                if value.connected && value.known { presented = appState.livePagesWidgetLink }
            }
            .onChange(of: appState.showLogin) { _, login in
                guard login else { return }
                if let presented {
                    if appState.livePagesWidgetLink == presented { appState.livePagesWidgetLink = nil }
                    self.presented = nil
                }
                // A tap held while signed in goes with the sign-out, one held
                // behind an open sheet too.
                if appState.livePagesWidgetLink != nil, let waiting = tap,
                   !waiting.stays(workspace: reading.workspace, signInShown: true) {
                    appState.livePagesWidgetLink = nil
                }
            }
            .sheetAboveAll(item: Binding(
                get: { appState.showLogin ? nil : presented },
                set: { value in
                    if appState.livePagesWidgetLink == presented { appState.livePagesWidgetLink = value }
                    presented = value
                }
            ), preferredColorScheme: appState.themePreference.colorScheme) { link in
                LivePagesWidgetDestination(appState: appState, link: link)
                    .environmentObject(appState)
            }
    }
}

private struct LivePagesWidgetDestination: View {
    @ObservedObject var appState: AppState
    let link: LivePagesWidgetLink
    @Environment(\.dismiss) private var dismiss
    // A sheet is above RootView's shield, so it covers itself for the app switcher, as NeedsYouWidgetSheet does.
    @Environment(\.scenePhase) private var scenePhase
    @State private var owner: WidgetWorkspaceID?
    @State private var page: PageSummary?
    @State private var finished = false

    var body: some View {
        Group {
            if let page, owner == appState.livePagesWorkspace {
                PageViewerSheet(summary: page, client: appState.pagesClient)
                    .environment(\.gatewayMediaFiles, appState.gatewayMediaResolver)
            } else {
                NavigationStack {
                    Group {
                        if link == .list {
                            PagesBrowser(appState: appState)
                        } else if finished {
                            Text(AppLocalization.string("Page no longer on the host", table: .chat))
                        } else {
                            ProgressView()
                        }
                    }
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                }
            }
        }
        .overlay {
            if ScenePrivacyShield.isRequired(
                scenePhase: scenePhase, showLogin: false, showingContent: true,
                requiresBiometricLock: appState.activeDashboardRequiresBiometricLock
                    || appState.floatingCardDashboardRequiresBiometricLock,
                unlockAwaitsActive: appState.biometricUnlockAwaitsActive
            ) {
                Color(.systemBackground)
                    .ignoresSafeArea()
                    .overlay(Image(systemName: "lock.fill").scaledFont(.largeTitle).foregroundStyle(.secondary))
                    .accessibilityHidden(true)
            }
        }
        .onAppear { appState.livePagesWidgetSheetOpen = true }
        .onDisappear { appState.livePagesWidgetSheetOpen = false }
        .onChange(of: appState.livePagesWorkspace) { _, _ in dismiss() }
        .task {
            guard link != .list else { return }
            defer { finished = true }
            guard let workspace = appState.livePagesWorkspace, appState.supportsPages,
                  let row = LivePagesWidgetSnapshot.read(from: appState.livePagesWidgetURL)?
                      .resolve(link, in: workspace, host: appState.livePagesWidgetHost(for: workspace.dashboardID)),
                  PagesClient.isPageID(row.slug)
            else { return }
            owner = workspace
            page = PageSummary(["id": row.slug, "title": row.title])
        }
    }
}
