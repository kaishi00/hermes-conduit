import Foundation

extension AppState {
    /// Match the Workbench's chat folder. A docked chat, room, pending
    /// switch or unloaded chat must never fall back to the main host.
    var codeWorkspace: CodeWorkspace? {
        guard actingOnRuntimeOnScreen, farChat == nil, activeRoomSurface == nil,
              !showLogin, !isProfileSwitching, !chatScreenAwaitsAnotherChat,
              let id = activeDashboardID, let saved = savedDashboardRegistry.dashboard(with: id),
              let session = activeSessionId, !session.isEmpty, let folder = chatWorkspaceFolder,
              // The current terminal host trims path edges before opening a shell.
              folder.utf8.elementsEqual(runtime.cwd.utf8)
        else { return nil }
        return CodeWorkspace(dashboard: id, baseURL: saved.normalizedURL, profile: workspaceProfile, folder: folder)
    }
    /// UI ownership survives a temporary chat-opening fence or disconnect.
    /// A new dashboard, address, selected profile, account, or the sign-in
    /// screen invalidates the retained viewer and its local scrollback.
    var codeResumeOwner: CodeResumeScope? {
        let profile = runtimeOnScreen.activeProfile
        guard !showLogin, let id = dashboardIDOnScreen,
              let saved = savedDashboardRegistry.dashboard(with: id), !profile.isEmpty else { return nil }
        return CodeResumeScope(dashboard: id, baseURL: saved.normalizedURL,
                               profile: profile, account: CodeAccounts(defaults: defaults)[id])
    }

    /// This dashboard is connected: an earlier unnamed sign-in's shortcuts go,
    /// unless this one can still be rolled back to it.
    func codeSignInConnected(_ id: UUID) {
        guard !codeSignInsOnTrial.contains(id) else { return }
        CodeAccounts(defaults: defaults).signInConnected(id)
    }

    /// A native sign-in is past its last rollback, `connected` or not.
    func endCodeSignInTrial(_ id: UUID, connected: Bool) {
        codeSignInsOnTrial.remove(id)
        if connected { codeSignInConnected(id) }
    }

    /// Notes whose Code page this connection shows. Every connection passes
    /// here, so one taken up again keeps the account its sign-in named.
    func noteCodeAccount(dashboardID id: UUID, signIn: CodeSignIn?, takenUp: Bool) {
        let accounts = CodeAccounts(defaults: defaults)
        let user: String?
        switch signIn {
        case .browser: return accounts.connected(id)
        case .password(let name): user = name
        // A combined dashboard signs in quietly with its saved password, and
        // is first noted here when it's taken up.
        case nil: user = takenUp && accounts[id] == nil ? savedSignInCredentials(dashboardID: id)?.username : nil
        }
        let grant = dashboardTicketBridge?.nativeOAuthSession?.currentTokens
        accounts.connected(id, provider: grant?.provider, user: grant?.isSessionToken == true ? nil : grant?.userID,
                           agent: grant?.cloudAgent, passwordUser: user)
    }

    /// The connection fence is stricter than UI ownership: pending
    /// transitions may neither discover, attach nor send terminal input.
    var codeResumeScope: CodeResumeScope? {
        guard actingOnRuntimeOnScreen, farChat == nil, activeRoomSurface == nil,
              !isProfileSwitching, !chatScreenAwaitsAnotherChat,
              let owner = codeResumeOwner, activeDashboardID == owner.dashboard,
              activeProfile == owner.profile else { return nil }
        return owner
    }
}

private struct DashboardCodeListing: Decodable {
    let available, enabled: Bool
    let terminals: [CodeShell]

    var running: [CodeShell] {
        get throws {
            guard available, enabled else { throw CodeFailure.unavailable }
            return terminals.filter { !$0.exited }
        }
    }
}

@MainActor
private func codeBridge(_ app: AppState?, dashboard: UUID, baseURL: String) -> DashboardTicketBridge? {
    guard let app, app.isConnected, app.notifierPlugin.reports("terminals"),
          let bridge = app.dashboardTicketBridge,
          bridge.requestAuthorizer.dashboardID == dashboard,
          bridge.requestAuthorizer.baseURL == baseURL,
          !bridge.requestAuthorizer.isInvalidated
    else { return nil }
    return bridge
}

@MainActor
private func codeRequest<T: Decodable>(_ path: String, method: String = "GET",
                                       body: [String: Any]? = nil,
                                       bridge: @escaping @MainActor @Sendable () -> DashboardTicketBridge?) async throws -> T {
    guard let owner = bridge() else { throw CodeFailure.changed }
    let result = try await owner.requestJSON(path: path, method: method,
                                             body: body, timeoutMilliseconds: 20_000,
                                             readsOnly: method == "GET", beforeSend: { [weak owner] in
        guard let owner, bridge() === owner, !Task.isCancelled else { throw CodeFailure.changed }
    })
    guard bridge() === owner, !Task.isCancelled, result["ok"] as? Bool == true else {
        throw CodeFailure.changed
    }
    return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: result))
}

@MainActor
func discoverCodeTerminals(app: AppState, scope: CodeResumeScope) async throws -> [CodeResumeTarget] {
    let listing: DashboardCodeListing = try await codeRequest(scope.listPath) { [weak app] in
        guard app?.codeResumeScope == scope else { return nil }
        return codeBridge(app, dashboard: scope.dashboard, baseURL: scope.baseURL)
    }
    // Preserve duplicate IDs until validation; never guess between two rows.
    _ = try listing.running
    return scope.targets(listing.terminals)
}

@MainActor
final class DashboardCodeHost: CodeHost {
    private weak var app: AppState?
    let workspace: CodeWorkspace

    let shortcutAccount: String?
    private let resumeScope: CodeResumeScope?

    init(app: AppState, workspace: CodeWorkspace) {
        self.app = app
        self.workspace = workspace
        shortcutAccount = app.codeResumeOwner?.account
        resumeScope = nil
    }

    init(app: AppState, resume: CodeResumeTarget) {
        self.app = app
        workspace = resume.workspace
        shortcutAccount = resume.scope.account
        resumeScope = resume.scope
    }

    private var bridge: DashboardTicketBridge? {
        guard let app, let owner = app.codeResumeOwner, owner.account == shortcutAccount else { return nil }
        if let resumeScope {
            guard app.codeResumeScope == resumeScope else { return nil }
        } else {
            guard app.codeWorkspace == workspace else { return nil }
        }
        return codeBridge(app, dashboard: workspace.dashboard, baseURL: workspace.baseURL)
    }
    var current: Bool { bridge != nil }
    var ownsShortcuts: Bool {
        guard let app else { return false }
        return CodeAccounts(defaults: app.defaults)[workspace.dashboard] == shortcutAccount
    }
    var shortcutDefaults: UserDefaults? { app?.defaults }
    var endGate: CodeEndGate? { app?.codeEndGate }
    var connectionIdentity: ObjectIdentifier? { bridge.map(ObjectIdentifier.init) }

    private func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> T {
        try await codeRequest(path, method: method, body: body) { [weak self] in self?.bridge }
    }

    func list() async throws -> [CodeShell] {
        let listing: DashboardCodeListing = try await request(workspace.listPath())
        _ = try listing.running
        return listing.terminals
    }

    func create() async throws -> CodeShell {
        guard resumeScope == nil else { throw CodeFailure.invalid }
        struct Created: Decodable { let terminal: CodeShell }
        let created: Created = try await request(workspace.createPath, method: "POST", body: ["root": workspace.folder])
        return created.terminal
    }

    func rename(_ shell: CodeShell, title: String) async throws -> CodeShell {
        struct Renamed: Decodable { let terminal: CodeShell }
        guard let name = CodeShell.validTitle(title) else { throw CodeFailure.invalid }
        let result: Renamed = try await request(workspace.renamePath, method: "POST",
                                                body: ["id": shell.id, "title": name])
        guard result.terminal.isSame(as: shell) else { throw CodeFailure.invalid }
        return result.terminal
    }

    func end(_ shell: CodeShell) async throws {
        guard let owner = bridge else { throw CodeFailure.changed }
        do {
            // An accepted DELETE is not retried. If the dashboard accepted it
            // and then the bridge changed under a switch, that is still an
            // ended shell, not a refusal (the gate must not keep it).
            let answer = try await owner.requestJSON(
                path: workspace.endPath(id: shell.id),
                method: "DELETE",
                timeoutMilliseconds: 20_000,
                readsOnly: false,
                beforeSend: { [weak self, weak owner] in
                    guard let owner, self?.bridge === owner, !Task.isCancelled else { throw CodeFailure.changed }
                },
                acceptAfterSwitch: true)
            guard answer["ok"] as? Bool == true else { throw CodeFailure.changed }
        } catch DashboardTicketBridgeError.http(404, _) {
            // Already gone: its shell ended, or the dashboard restarted.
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
