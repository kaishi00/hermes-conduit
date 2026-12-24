import Foundation
import StoreKit

/// How this copy of Conduit was installed, as Apple signs it.
enum ConduitBuildKind {
    /// Whether it came from TestFlight. App Store copies and builds run
    /// from Xcode say no, and so does one Apple couldn't answer for.
    static func isTestFlight() async -> Bool {
        guard case .verified(let transaction)? = try? await AppTransaction.shared else { return false }
        return transaction.environment == .sandbox
    }
}

/// The new way of working is on by default for the people testing it: a
/// TestFlight build turns it on for each Hermes it connects to. The host
/// keeps a choice already made, and a bot's own switch (Edit Bot > Work)
/// always wins, so asking again changes nothing.
extension AppState {
    static let managedWorkCapability = "managed-work"

    /// Whether this Hermes still has to be told: once for each dashboard
    /// while Conduit runs.
    static func tellsManagedWork(_ plugin: NotifierPluginStatus, dashboard: UUID?, told: Set<UUID>) -> Bool {
        guard let dashboard, plugin.reports(managedWorkCapability) else { return false }
        return !told.contains(dashboard)
    }

    func turnOnManagedWork(on plugin: NotifierPluginStatus, bridge: DashboardTicketBridge, dashboard: UUID?) async {
        await turnOnManagedWork(on: plugin, dashboard: dashboard, isTestFlight: { await ConduitBuildKind.isTestFlight() }) { path, body in
            try await bridge.requestJSON(path: path, method: "POST", body: body, timeoutMilliseconds: 30_000)
        }
    }

    func turnOnManagedWork(on plugin: NotifierPluginStatus, dashboard: UUID?, isTestFlight: @MainActor () async -> Bool,
                           send: @MainActor (String, [String: Any]) async throws -> [String: Any]) async {
        guard Self.tellsManagedWork(plugin, dashboard: dashboard, told: managedWorkTold), let dashboard else { return }
        managedWorkTold.insert(dashboard)
        guard await isTestFlight() else { return }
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
