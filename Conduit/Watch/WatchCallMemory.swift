import Foundation

// A saved switch isn't a running call's permission. Capture the change stamps
// synchronously at admission, before even a far dashboard is woken. Keep the
// same snapshot for repeated starts. Only the chosen server/profile/mode counts.
struct WatchMemoryStart {
    fileprivate var changes: [String: UUID] = [:]
    var denied = false
    var scope: UUID?

    mutating func record(_ old: VoiceProfilePreferences, _ new: VoiceProfilePreferences, key: String) -> [String] {
        var disabled: [String] = []
        for mode in LiveVoiceModeName.all where old.sharesWatchMemory(mode) != new.sharesWatchMemory(mode) {
            let scopeKey = mode.storageID + ":" + key
            changes[scopeKey] = UUID()
            if !new.sharesWatchMemory(mode) { disabled.append(scopeKey) }
        }
        return disabled
    }
}

/// A link start and a ring handoff may both prepare the same logical call.
/// Keep the same scope even after the first preparation has completed.
struct WatchMemoryAdmissions {
    private var last: (id: UInt32, start: WatchMemoryStart)?

    mutating func start(_ id: UInt32, snapshot: WatchMemoryStart, known: Bool, ended: Bool) -> WatchMemoryStart {
        if let last, last.id == id, !ended { return last.start }
        var start = snapshot
        start.scope = UUID()
        if known || ended { start.denied = true }
        last = (id, start)
        return start
    }
}

private extension VoiceProfilePreferences {
    func sharesWatchMemory(_ mode: LiveVoiceModeName) -> Bool {
        switch mode {
        case .geminiLive: return geminiLiveMemory == true
        case .qwenLive: return qwenLiveMemory == true
        case .grokLive: return grokLiveMemory == true
        case .gptLive: return gptLiveMemory == true
        case .localLive: return false
        }
    }
}

/// Phone-only. Only the opaque scope is shared: never put facts into
/// reusable setup, reconnect history or handoff. A restarted broker
/// can still recover the jobs, but cannot manufacture fresh permission.
@MainActor
final class WatchCallMemory {
    private weak var app: AppState?
    private weak var bridge: DashboardTicketBridge?
    private let owner: WatchDirectConnection
    private let mode: LiveVoiceModeName
    private let gateway: String
    private let key: String
    private let stamp: UUID?
    private let id: UUID
    private(set) var serverBacked = false
    private var legacy = false
    private var negotiated = false
    private var context: GeminiLiveMemoryContext?
    private var ended = false

    init?(app: AppState, owner: WatchDirectConnection, mode: LiveVoiceModeName, start: WatchMemoryStart) {
        guard !start.denied, let gateway = app.connection?.baseUrl, let bridge = app.dashboardTicketBridge,
              app.loadVoiceProfilePreferences(profile: owner.profile, gateway: gateway).sharesWatchMemory(mode) else { return nil }
        id = start.scope ?? UUID()
        self.app = app
        self.bridge = bridge
        self.owner = owner
        self.mode = mode
        self.gateway = gateway
        let key = mode.storageID + ":" + app.voicePreferencesKey(profile: owner.profile, gateway: gateway)
        self.key = key
        stamp = start.changes[key]
        guard allowed else { return nil }
    }

    // Absence of a grant echo can mean the Watch already revoked. Only
    // select the interactive path before asking, from a fresh report on
    // the pinned bridge. Never downgrade on retry or grant renewal.
    static func isLegacy(_ report: [String: Any]) -> Bool {
        guard WatchMemoryRead.flag(report["ok"]),
              case .reported(let version?, let capabilities) = NotifierPluginStatus.state(from: report),
              capabilities.contains("memory"), !capabilities.contains("watch-memory-v1") else { return false }
        // 0.323.1 shipped unscoped (213bd5c1). The later #1850 merge
        // advertised v1 before the bump, so capability always wins above.
        // Files can update before the dashboard restarts. Its loaded routes
        // decide; a missing report or an explicitly unknown runtime cannot.
        let running: String
        if let runtime = NotifierPluginStatus.runtime(from: report) {
            guard let loaded = runtime.loadedVersion else { return false }
            running = loaded
        } else {
            running = version
        }
        let parts = running.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              !NotifierPluginStatus.isOlder(running, than: "0.4.0") else { return false }
        return !NotifierPluginStatus.isOlder("0.323.1", than: running)
    }

    func negotiate() async {
        guard !negotiated, let app, let bridge, allowed else { return }
        negotiated = true
        guard !app.watchMemoryOutbox.known(id) else { return }
        if case .reported(_, let caps) = app.notifierPlugin.state, caps.contains("watch-memory-v1") { return }
        let report = try? await bridge.requestJSON(path: NotifierPluginStatus.path, method: "GET", body: nil,
            timeoutMilliseconds: 2000, readsOnly: true, retriesDroppedRead: false) { [weak self] in
                guard self?.allowed == true else { throw CancellationError() }
            }
        guard allowed, let report, Self.isLegacy(report), !app.watchMemoryOutbox.known(id) else { return }
        legacy = true
        app.watchMemoryOutbox.register(id, owner: owner, key: key, gateway: gateway,
                                        parameter: app.notifierPlugin.dashboardProfileParameter, server: false)
    }

    var handoffTicket: UUID? { serverBacked || legacy ? ticket : nil }

    /// A ring and its paired-link start can overlap. The Watch ignores a
    /// second handoff once running, so don't orphan its original ticket
    /// when preparing the same call again (even if that context read fails).
    func retained(for start: WatchMemoryStart, connection: WatchDirectConnection,
                  mode requested: LiveVoiceModeName?) -> WatchCallMemory? {
        guard !start.denied, start.scope == id, start.changes[key] == stamp,
              owner == connection, mode == requested, handoffTicket != nil else { return nil }
        return self
    }

    /// An Off during grant creation must fence the response even after restart.
    func register() -> UUID? {
        guard !legacy, let app, let ticket else { return nil }
        app.watchMemoryOutbox.register(ticket, owner: owner, key: key, gateway: gateway, parameter: app.notifierPlugin.dashboardProfileParameter)
        return ticket
    }

    func accepted(_ scope: UUID?) {
        guard !legacy else { return }
        guard scope == id else { retire(); return }
        serverBacked = true
        context = nil
    }

    func retire() {
        ended = true
        context = nil
    }

    private var allowed: Bool {
        guard !ended, let app, let bridge, !app.watchMemoryOutbox.denied(id),
              app.watchMemoryStart.changes[key] == stamp,
              app.watchConnectionIsCurrent(owner),
              app.loadVoiceProfilePreferences(profile: owner.profile, gateway: gateway).sharesWatchMemory(mode) else { return false }
        let runtime = owner.farDashboardID.flatMap { app.watchFarRuntime($0) } ?? app.runtimeOnScreen
        return runtime.dashboardTicketBridge === bridge && runtime.connection?.baseUrl == gateway
    }

    private var client: GeminiLiveTokenClient {
        let profile = owner.profile
        return GeminiLiveTokenClient(profile: { profile }) { [weak self] path, method, body, timeout in
            guard let self, self.allowed, let bridge = self.bridge else { throw CancellationError() }
            let value = try await bridge.requestJSON(path: path, method: method, body: body,
                timeoutMilliseconds: timeout, readsOnly: true, retriesDroppedRead: false) { [weak self] in
                    guard self?.allowed == true, !Task.isCancelled else { throw CancellationError() }
                }
            guard self.allowed, !Task.isCancelled else { throw CancellationError() }
            return value
        }
    }

    func load() async -> WatchCallMemory? {
        guard let loaded = await client.memoryContext(), allowed else { return nil }
        context = loaded
        providerRecall = loaded.canRecall
        return self
    }

    private var providerRecall = false
    var ticket: UUID? { allowed && (context != nil || serverBacked) ? id : nil }
    var canRecall: Bool { mode != .gptLive && ticket != nil && providerRecall }

    func read(ticket: UUID, query: String?, failed: () -> Void = {}) async -> String? {
        guard legacy, self.ticket == ticket, let context else { return nil }
        if let query {
            guard canRecall, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            do {
                let result = try await client.recallMemory(query: query)
                guard self.ticket == ticket else { return nil }
                return result.isEmpty ? "Nothing in memory about that." : result
            } catch {
                if self.ticket == ticket, !Task.isCancelled { failed() }
                return nil
            }
        }
        // These are background notes, never turns or saved user speech.
        if mode == .gptLive {
            return GPTLiveConversationController.memoryBlock(context.text.replacingOccurrences(
                of: "</hermes_memory>", with: "</ hermes_memory>", options: .caseInsensitive))
        }
        return GeminiLiveConversationController.memoryInstructions(context)
    }
}
