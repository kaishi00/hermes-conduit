//
//  AppState+Pages.swift
//  Conduit
//
//  Live Pages (PagesClient): the pages Hermes publishes and keeps on the
//  host, listed on their own page (a tab, or from the Sessions bar and Bots
//  Home) and under Artifacts' Live Pages chip, for the profile in use,
//  All's other profiles, each bot's and every combined dashboard's.
//

import Foundation

extension AppState {
    /// Whether the host's notifier plugin keeps Live Pages.
    var supportsPages: Bool {
        notifierPlugin.reports(PagesClient.capability)
    }

    /// The stores the list reads, as Artifacts' page does (Eric,
    /// 2026-12-08): the profile in use, All's other profiles when All is
    /// on, each bot's profile (a bot publishes into its own), then every
    /// other combined dashboard whose plugin keeps pages, profile by
    /// profile through its kept connection.
    var pageSources: [PageSource] {
        var sources: [PageSource] = []
        if supportsPages {
            var listed = [activeProfile]
            if isAllProfilesChatsOn {
                listed += allProfilesIncluded.filter { !Self.profilesMatch($0, activeProfile) }
            }
            sources += listed.map { profile in
                PageSource(profile: profile,
                           label: Self.profilesMatch(profile, activeProfile) ? nil : profileDisplayName(profile))
            }
            for bot in botRoster where !listed.contains(where: { Self.profilesMatch($0, bot.name) }) {
                sources.append(PageSource(profile: bot.name, label: bot.displayLabel))
            }
        }
        for dashboard in otherCombinedArtifactDashboards
        where runtime(for: dashboard.id)?.notifierPlugin.reports(PagesClient.capability) == true {
            for profile in dashboard.profiles {
                let label = profile == "default" ? dashboard.name : "\(dashboard.name) · \(profile)"
                sources.append(PageSource(profile: profile, label: label, dashboardID: dashboard.id))
            }
        }
        return sources
    }

    /// A bot's own store, for its overview: nil where its dashboard's
    /// plugin keeps no pages (another combined dashboard's through its
    /// kept connection).
    func botPageSource(_ profile: String, far dashboardID: UUID?) -> PageSource? {
        Self.botPageSource(profile, far: dashboardID, onScreen: activeDashboardID, servesHere: supportsPages) { id in
            runtime(for: id)?.notifierPlugin.reports(PagesClient.capability) == true
        }
    }

    /// The choice itself: the dashboard on screen's store (also when
    /// `far` names it), or another dashboard's where it keeps pages.
    static func botPageSource(_ profile: String, far dashboardID: UUID?, onScreen: UUID?,
                              servesHere: Bool, servesFar: (UUID) -> Bool) -> PageSource? {
        if let dashboardID, dashboardID != onScreen {
            return servesFar(dashboardID) ? PageSource(profile: profile, dashboardID: dashboardID) : nil
        }
        return servesHere ? PageSource(profile: profile) : nil
    }

    /// A kept dashboard can replace its bridge without changing the set of
    /// profiles or the connection of the dashboard on screen.
    func pageBridge(for source: PageSource) -> ObjectIdentifier? {
        if let id = source.dashboardID {
            return keptDashboardRuntimes[id].map { ObjectIdentifier($0.bridge) }
        }
        return isConnected ? dashboardTicketBridge.map { ObjectIdentifier($0) } : nil
    }

    /// Whether any store the list reads keeps pages: the dashboard on
    /// screen's, or another combined one's.
    var offersPages: Bool {
        supportsPages || !pageSources.isEmpty
    }

    /// The profile in use's pages, through the dashboard on screen.
    var pagesClient: PagesClient {
        pagesClient(for: PageSource(profile: activeProfile))
    }

    /// A store's pages: the dashboard on screen's, or another combined
    /// dashboard's through its kept connection, while it has one.
    func pagesClient(for source: PageSource) -> PagesClient {
        if let pagesClientOverride { return pagesClientOverride(source) }
        let visit = dashboardSwitchGeneration
        let plugin = if let id = source.dashboardID { keptDashboardRuntimes[id]?.notifierPlugin } else { Optional(notifierPlugin) }
        return PagesClient(profile: source.profile, request: { [weak self] path, method, body in
            // A request a switch outdated would read or write another
            // dashboard's page of the same id.
            guard let self, visit == self.dashboardSwitchGeneration else { throw DashboardTicketBridgeError.notReady }
            let bridge: DashboardTicketBridge?
            if let id = source.dashboardID {
                bridge = id != self.activeDashboardID ? self.keptDashboardRuntimes[id]?.bridge : nil
            } else {
                bridge = self.dashboardTicketBridge
            }
            guard let bridge else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestJSON(path: path, method: method, body: body,
                                                timeoutMilliseconds: method == "GET" ? 30_000 : 20_000)
        }, exports: plugin?.reports(CardExportAccess.capability) == true)
    }
}