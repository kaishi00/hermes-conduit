import SwiftUI
import UIKit
import WidgetKit

extension AppState {
    var livePagesWorkspace: WidgetWorkspaceID? {
        guard let id = activeDashboardID, savedDashboardRegistry.dashboard(with: id) != nil else { return nil }
        return WidgetWorkspaceID(dashboardID: id, profile: activeProfile)
    }

    func replaceLivePagesWidget(_ snapshot: LivePagesWidgetSnapshot?) {
        if (try? LivePagesWidgetSnapshot.replace(snapshot)) == true {
            WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.livePages)
        }
    }

    // A timeline read during lock can fail even though the snapshot did
    // not change. Reload from disk on recovery, without needing the host.
    func reloadReadableLivePagesWidget() {
        guard !showLogin, let workspace = livePagesWorkspace,
              LivePagesWidgetSnapshot.read()?.workspace == workspace else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.livePages)
    }

    func removeLivePagesWidget(dashboardID: UUID) {
        guard LivePagesWidgetSnapshot.read()?.workspace.dashboardID == dashboardID else { return }
        livePagesReadRevision &+= 1
        replaceLivePagesWidget(nil)
    }

    func removeLivePageFromWidget(_ row: PageRow) {
        guard row.source.dashboardID == nil, row.source.profile == activeProfile else { return }
        // Invalidate a read begun before the delete even if this is the
        // first refresh and no snapshot has been written yet.
        livePagesReadRevision &+= 1
        guard let kept = LivePagesWidgetSnapshot.read(), kept.workspace == livePagesWorkspace else { return }
        replaceLivePagesWidget(LivePagesWidgetSnapshot(workspace: kept.workspace,
                                                       pages: kept.pages.filter { $0.slug != row.page.id }))
    }

    /// Also used by pull-to-refresh in the app. The widget follows just
    /// the current profile, never another store with the same page slug.
    func publishLivePages(_ pages: [PageSummary], for workspace: WidgetWorkspaceID) {
        guard livePagesWidgetInstalled, workspace == livePagesWorkspace, supportsPages else { return }
        livePagesReadRevision &+= 1
        let rows = pages.prefix(100).map {
            LivePagesWidgetSnapshot.Page(workspace: workspace, slug: $0.id, title: $0.title,
                                         summary: $0.description, version: $0.current, updated: $0.updatedAt)
        }
        replaceLivePagesWidget(LivePagesWidgetSnapshot(workspace: workspace, pages: rows))
    }

    /// No background credentials. Refresh on return, reconnect and workspace
    /// changes, only while the user has installed the widget.
    func refreshLivePagesWidget() async {
        let workspace = livePagesWorkspace
        if let workspace, let old = LivePagesWidgetSnapshot.read(), old.workspace != workspace {
            replaceLivePagesWidget(nil)
        }
        guard let workspace, workspace.isValid, !showLogin, isConnected, notifierPlugin.state != .unknown else { return }
        let visit = dashboardSwitchGeneration
        guard let installed = await installedWidgetKinds()?.contains(ConduitWidgetKind.livePages),
              !Task.isCancelled, visit == dashboardSwitchGeneration, workspace == livePagesWorkspace else { return }
        livePagesWidgetInstalled = installed
        guard installed, supportsPages else {
            replaceLivePagesWidget(nil)
            return
        }
        let revision = livePagesReadRevision
        guard let pages = try? await pagesClient.list(), !Task.isCancelled, !showLogin,
              visit == dashboardSwitchGeneration, revision == livePagesReadRevision else { return }
        publishLivePages(pages, for: workspace)
    }
}

extension PagesListModel {
    /// Publish a completed read, never a partial list during a dashboard
    /// switch or an optimistic delete the host might still refuse.
    func reloadPages(_ listed: [PageSource], in app: AppState) async {
        let visit = app.dashboardSwitchGeneration
        let owner = app.livePagesWorkspace
        let revision = app.livePagesReadRevision
        let receipt = await reloadWithReceipt(listed, client: app.pagesClient(for:))
        guard !Task.isCancelled, app.livePagesWidgetInstalled, visit == app.dashboardSwitchGeneration,
              revision == app.livePagesReadRevision, let owner,
              let pages = widgetPages(for: owner.profile, after: receipt) else { return }
        app.publishLivePages(pages, for: owner)
    }
}

struct LivePagesWidgetHost: ViewModifier {
    @ObservedObject var appState: AppState
    @Environment(\.scenePhase) private var phase

    private struct Reading: Equatable {
        let workspace: WidgetWorkspaceID?
        let active, connected, known, supported: Bool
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
            .sheetAboveAll(item: Binding(
                get: { reading.connected && reading.known ? appState.livePagesWidgetLink : nil },
                set: { appState.livePagesWidgetLink = $0 }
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
    @State private var owner: WidgetWorkspaceID?
    @State private var page: PageSummary?
    @State private var finished = false

    var body: some View {
        Group {
            if let page, owner == appState.livePagesWorkspace {
                PageViewerSheet(summary: page, client: appState.pagesClient)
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
        .onChange(of: appState.livePagesWorkspace) { _, _ in dismiss() }
        .task {
            guard link != .list else { return }
            defer { finished = true }
            guard let workspace = appState.livePagesWorkspace, appState.supportsPages,
                  let row = LivePagesWidgetSnapshot.read()?.resolve(link, in: workspace),
                  PagesClient.isPageID(row.slug)
            else { return }
            owner = workspace
            page = PageSummary(["id": row.slug, "title": row.title])
        }
    }
}
