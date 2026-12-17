import Foundation

/// Edit Bot > Events: a bot's connector event rules, through its host's
/// notifier plugin (docs/FEATURE_MAP.md "Connector events in a Bot Chat").
extension AppState {
    /// Whether the connected plugin serves the rules (notifier 0.287+).
    var servesConnectorEvents: Bool { notifierPlugin.reports(ConnectorEventsClient.capability) }

    func connectorEventsClient(profile: String) -> ConnectorEventsClient {
        let runtime = shownRuntime
        return ConnectorEventsClient(
            profile: profile,
            parameter: notifierPlugin.dashboardProfileParameter,
            request: { [weak runtime] path, method, body in
                guard let bridge = runtime?.dashboardTicketBridge else { throw DashboardTicketBridgeError.notReady }
                return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: 30_000)
            }
        )
    }
}
