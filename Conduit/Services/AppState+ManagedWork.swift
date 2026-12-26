import Foundation

/// The new way of working is on by default from Conduit 2.8.0 on: the app
/// that draws it turns it on for each Hermes it connects to, so an older
/// Conduit alone never does (Eric, 2026-12-25). The host keeps a choice
/// already made, and a bot's own switch (Edit Bot > Work) always wins, so
/// asking again changes nothing.
extension AppState {
    static let managedWorkCapability = "managed-work"

    /// Whether this Hermes still has to be told: once for each dashboard
    /// while Conduit runs.
    static func tellsManagedWork(_ plugin: NotifierPluginStatus, dashboard: UUID?, told: Set<UUID>) -> Bool {
        guard let dashboard, plugin.reports(managedWorkCapability) else { return false }
        return !told.contains(dashboard)
    }

    func turnOnManagedWork(on plugin: NotifierPluginStatus, bridge: DashboardTicketBridge, dashboard: UUID?) async {
        await turnOnManagedWork(on: plugin, dashboard: dashboard) { path, body in
            try await bridge.requestJSON(path: path, method: "POST", body: body, timeoutMilliseconds: 30_000)
        }
    }

    func turnOnManagedWork(on plugin: NotifierPluginStatus, dashboard: UUID?,
                           send: @MainActor (String, [String: Any]) async throws -> [String: Any]) async {
        guard Self.tellsManagedWork(plugin, dashboard: dashboard, told: managedWorkTold), let dashboard else { return }
        managedWorkTold.insert(dashboard)
        do {
            let answer = try await send(BotWorkSettingsClient.path, ["managed_work_host": "on"])
            // It answers with what this Hermes runs now, its own earlier choice included.
            guard answer["managed_work_host"] is String else { throw BotWorkstreamsClient.Failure.malformed }
        } catch {
            // The next connection asks again.
            managedWorkTold.remove(dashboard)
        }
    }
}
