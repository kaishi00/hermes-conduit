import Foundation

// A saved switch isn't a running call's permission. Capture the change stamps
// synchronously at admission, before even a far dashboard is woken. Keep the
// same snapshot for repeated starts. Only the chosen server/profile/mode counts.
struct WatchMemoryStart {
    fileprivate var changes: [String: UUID] = [:]
    var denied = false

    mutating func record(_ old: VoiceProfilePreferences, _ new: VoiceProfilePreferences, key: String) {
        for mode in LiveVoiceModeName.all where old.sharesWatchMemory(mode) != new.sharesWatchMemory(mode) {
            changes[mode.storageID + ":" + key] = UUID()
        }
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

/// Phone-only. Never persist the ticket or its facts in a grant, ledger,
/// reusable Watch setup, reconnect history or handoff. A restarted broker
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
    private let id = UUID()
    private var context: GeminiLiveMemoryContext?
    private var ended = false

    init?(app: AppState, owner: WatchDirectConnection, mode: LiveVoiceModeName, start: WatchMemoryStart) {
        guard !start.denied, let gateway = app.connection?.baseUrl, let bridge = app.dashboardTicketBridge,
              app.loadVoiceProfilePreferences(profile: owner.profile, gateway: gateway).sharesWatchMemory(mode) else { return nil }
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

    func retire() {
        ended = true
        context = nil
    }

    private var allowed: Bool {
        guard !ended, let app, let bridge, app.watchMemoryStart.changes[key] == stamp,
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
        return self
    }

    var ticket: UUID? { allowed && context != nil ? id : nil }
    var canRecall: Bool { mode != .gptLive && ticket != nil && context?.canRecall == true }

    func read(ticket: UUID, query: String?) async -> String? {
        guard self.ticket == ticket, let context else { return nil }
        if let query {
            guard canRecall, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let result = try? await client.recallMemory(query: query), self.ticket == ticket else { return nil }
            return result.isEmpty ? "Nothing in memory about that." : result
        }
        // These are background notes, never turns or saved user speech.
        if mode == .gptLive {
            return GPTLiveConversationController.memoryBlock(context.text.replacingOccurrences(
                of: "</hermes_memory>", with: "</ hermes_memory>", options: .caseInsensitive))
        }
        return GeminiLiveConversationController.memoryInstructions(context)
    }
}
