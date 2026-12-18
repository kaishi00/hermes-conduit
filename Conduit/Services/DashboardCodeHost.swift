import Foundation

extension AppState {
    /// Match the Workbench's chat folder. A docked chat, room, pending
    /// switch or unloaded chat must never fall back to the main host.
    var codeWorkspace: CodeWorkspace? {
        guard actingOnRuntimeOnScreen, farChat == nil, activeRoomSurface == nil,
              !showLogin, !isProfileSwitching, !chatScreenAwaitsAnotherChat,
              let id = activeDashboardID, let saved = savedDashboardRegistry.dashboard(with: id),
              let session = activeSessionId, !session.isEmpty
        else { return nil }
        return CodeWorkspace(dashboard: id, baseURL: saved.normalizedURL, profile: workspaceProfile, folder: runtime.cwd)
    }
}

/// The bridge may wait for readiness or try another transport. Once any
/// attempt passed its final guard, a missing reply may mean the write ran.
@MainActor
final class CodeDispatch {
    private(set) var attempted = false

    func beforeSend(current: Bool) throws {
        guard current, !Task.isCancelled else { throw CodeFailure.changed }
        attempted = true
    }
}

@MainActor
final class DashboardCodeHost: CodeHost {
    private weak var app: AppState?
    let workspace: CodeWorkspace

    init(app: AppState, workspace: CodeWorkspace) {
        self.app = app
        self.workspace = workspace
    }

    private var bridge: DashboardTicketBridge? {
        guard let app, app.isConnected, app.codeWorkspace == workspace,
              app.notifierPlugin.reports("terminals"), let bridge = app.dashboardTicketBridge,
              bridge.requestAuthorizer.dashboardID == workspace.dashboard,
              bridge.requestAuthorizer.baseURL == workspace.baseURL,
              !bridge.requestAuthorizer.isInvalidated else { return nil }
        return bridge
    }
    var current: Bool { bridge != nil }

    private func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: Any]? = nil,
                                       dispatch: CodeDispatch? = nil) async throws -> T {
        let dispatch = dispatch ?? CodeDispatch()
        guard let owner = bridge else { throw CodeFailure.changed }
        let result = try await owner.requestJSON(path: path, method: method,
                                                 body: body, timeoutMilliseconds: 20_000,
                                                 readsOnly: method == "GET", beforeSend: { [weak self, weak owner] in
            try dispatch.beforeSend(current: owner != nil && self?.bridge === owner)
        })
        guard bridge === owner, !Task.isCancelled, result["ok"] as? Bool == true else { throw CodeFailure.changed }
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: result))
    }

    func list() async throws -> [CodeShell] {
        struct Listing: Decodable {
            let available, enabled: Bool
            let terminals: [CodeShell]
        }
        let listing: Listing = try await request(workspace.listPath())
        guard listing.available, listing.enabled else { throw CodeFailure.unavailable }
        return listing.terminals.filter { $0.matches(workspace) && !$0.exited }
    }

    func create() async throws -> CodeShell {
        struct Created: Decodable { let terminal: CodeShell }
        let created: Created = try await request(workspace.createPath, method: "POST", body: ["root": workspace.folder])
        guard created.terminal.matches(workspace) else { throw CodeFailure.invalid }
        return created.terminal
    }

    func rename(_ shell: CodeShell, title: String) async throws -> CodeShell {
        struct Renamed: Decodable { let terminal: CodeShell }
        guard shell.matches(workspace), let name = CodeShell.validTitle(title) else { throw CodeFailure.invalid }
        let result: Renamed = try await request(workspace.renamePath, method: "POST",
                                                body: ["id": shell.id, "title": name])
        guard result.terminal.id == shell.id, result.terminal.matches(workspace) else { throw CodeFailure.invalid }
        return result.terminal
    }

    func end(_ shell: CodeShell) async throws {
        struct Ended: Decodable {}
        guard shell.matches(workspace) else { throw CodeFailure.notSent }
        let dispatch = CodeDispatch()
        do {
            let _: Ended = try await request(workspace.endPath(id: shell.id), method: "DELETE", dispatch: dispatch)
        } catch where !dispatch.attempted {
            throw CodeFailure.notSent
        } catch DashboardTicketBridgeError.http(let status, _) where [400, 401, 403, 405, 422, 429].contains(status) {
            // Missing shell, server errors and transport failures do not say
            // whether a stop already took effect.
            throw CodeFailure.refused
        } catch DashboardTicketBridgeError.signInRequired {
            throw CodeFailure.refused
        }
    }

    func open(id: String, since: Int) async throws -> CodeSocket {
        guard let owner = bridge else { throw CodeFailure.changed }
        let ticket = try await owner.mintTicket()
        guard bridge === owner, !ticket.isEmpty, !Task.isCancelled else { throw CodeFailure.changed }
        let url = try ConnectionURLPolicy.webSocketURL(baseURL: workspace.baseURL,
            path: CodeWorkspace.path + "/socket", queryItems: workspace.socketQuery(ticket: ticket, id: id, since: since))
        let request = URLRequest(url: url).applyingProxyHeaders(cloudflare: owner.cloudflareAccess)
        let authorized = try await owner.requestAuthorizer.authorizeUpgrade(request)
        guard bridge === owner, !Task.isCancelled else { throw CodeFailure.changed }
        let socket = owner.requestAuthorizer.webSocketTask(with: authorized)
        socket.maximumMessageSize = 512 * 1024
        socket.resume()
        return DashboardCodeSocket(task: socket) { [weak self, weak owner] in
            guard let owner else { return false }
            return self?.bridge === owner
        }
    }
}

@MainActor
private final class DashboardCodeSocket: CodeSocket {
    let task: URLSessionWebSocketTask
    let current: () -> Bool
    init(task: URLSessionWebSocketTask, current: @escaping () -> Bool) {
        self.task = task
        self.current = current
    }
    func read() async throws -> Data {
        let message = try await task.receive()
        guard current() else { throw CodeFailure.changed }
        switch message {
        case .string(let text): return Data(text.utf8)
        case .data(let bytes): return bytes
        @unknown default: throw CodeFailure.invalid
        }
    }
    func send(_ text: String) async throws {
        guard current() else { throw CodeFailure.changed }
        try await task.send(.string(text))
    }
    func cancel() { task.cancel(with: .goingAway, reason: nil) }
}
