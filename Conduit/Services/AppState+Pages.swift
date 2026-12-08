//
//  AppState+Pages.swift
//  Conduit
//
//  Live Pages (PagesClient): the pages Hermes publishes and keeps on the
//  host, listed for the profile in use under Artifacts' Live Pages chip or
//  as a tab of their own.
//

import Foundation

extension AppState {
    /// Whether the host's notifier plugin keeps Live Pages.
    var supportsPages: Bool {
        notifierPlugin.reports(PagesClient.capability)
    }

    /// The profile in use's pages, through the dashboard on screen.
    var pagesClient: PagesClient {
        let visit = dashboardSwitchGeneration
        return PagesClient(profile: activeProfile) { [weak self] path, method, body in
            // A request a switch outdated would read or write another
            // dashboard's page of the same id.
            guard let self, visit == self.dashboardSwitchGeneration,
                  let bridge = self.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
            return try await bridge.requestJSON(path: path, method: method, body: body,
                                                timeoutMilliseconds: method == "GET" ? 30_000 : 20_000)
        }
    }
}
