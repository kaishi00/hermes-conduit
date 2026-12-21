import Foundation

/// One profile and device pair can have several overlapping grants. A late
/// Off targets only the original logical call; there is no queued On action.
/// Persist opaque scopes and routing only, never a Watch key or memory text.
@MainActor
final class WatchMemoryOutbox {
    private struct Entry: Codable {
        let scope: UUID
        let owner: WatchDirectConnection
        let key: String
        let gateway: String
        let parameter: String
        var until: Date
        var server = true
        var revoked = false
        var pending = false
    }
    private static let storage = "watch.voice.memory.scopes.v1"
    private weak var app: AppState?
    private var entries: [Entry]
    private var sending = Set<UUID>()
    private var retry: Task<Void, Never>?
    private var retrySeconds = 20

    init(_ app: AppState) {
        self.app = app
        let data = app.defaults.data(forKey: Self.storage) ?? Data()
        entries = ((try? JSONDecoder().decode([Entry].self, from: data)) ?? []).filter { $0.until > Date() }
    }

    func register(_ scope: UUID, owner: WatchDirectConnection, key: String, gateway: String, parameter: String, server: Bool = true) {
        // Grants live at most half an hour. Refresh on each renewal, with a
        // margin for a grant that is still being minted while Off arrives.
        let until = Date().addingTimeInterval(3600)
        if let index = entries.firstIndex(where: { $0.scope == scope }) {
            entries[index].until = until
            if server { entries[index].server = true }
        } else {
            entries.append(Entry(scope: scope, owner: owner, key: key, gateway: gateway, parameter: parameter, until: until, server: server))
        }
        save()
    }

    func known(_ scope: UUID) -> Bool { entries.contains { $0.scope == scope && $0.server } }

    func denied(_ scope: UUID) -> Bool { entries.contains { $0.scope == scope && $0.revoked } }

    /// Normal transport loss retains the connection. A sign-in interruption
    /// can remove it altogether while the Watch still has a running call.
    /// Never select a gateway by profile name alone.
    func offlineGateway(_ mode: LiveVoiceModeName, profile: String) -> String? {
        guard let app, app.connection == nil else { return nil }
        let dashboard = app.activeDashboardID?.uuidString ?? "-"
        let gateways = Set(entries.compactMap { entry -> String? in
            guard entry.until > Date(), entry.owner.dashboard == dashboard, entry.owner.profile == profile,
                  entry.key == mode.storageID + ":" + app.voicePreferencesKey(profile: profile, gateway: entry.gateway) else { return nil }
            return entry.gateway
        })
        if let id = app.activeDashboardID, let saved = app.savedDashboardRegistry.dashboard(with: id) {
            return gateways.first { $0.lowercased() == saved.normalizedURL.lowercased() }
        }
        return gateways.count == 1 ? gateways.first : nil
    }

    func pending(key: String) -> Bool {
        entries.contains { $0.key == key && $0.pending && $0.until > Date() }
    }

    func disable(key: String) {
        let scopes = entries.filter { $0.key == key && !$0.revoked }.map(\.scope)
        for scope in scopes { disable(scope) }
    }

    func disable(_ scope: UUID) {
        guard let index = entries.firstIndex(where: { $0.scope == scope }), !entries[index].revoked else { return }
        entries[index].revoked = true
        entries[index].pending = entries[index].server
        save()
        WatchVoiceLink.turnOffMemory(scope)
        flush()
    }

    private func save() {
        entries.removeAll { $0.until <= Date() }
        app?.defaults.set(try? JSONEncoder().encode(entries), forKey: Self.storage)
        app?.objectWillChange.send()
    }

    private func bridge(_ entry: Entry) -> DashboardTicketBridge? {
        guard let app else { return nil }
        let runtime: DashboardRuntime?
        if entry.owner.dashboard == (app.dashboardIDOnScreen?.uuidString ?? "-") {
            runtime = app.runtimeOnScreen
        } else if let id = UUID(uuidString: entry.owner.dashboard) {
            runtime = app.keptDashboardRuntimes[id]?.runtime
        } else { return nil }
        guard let runtime, let gateway = runtime.connection?.baseUrl,
              gateway == entry.gateway else { return nil }
        return runtime.dashboardTicketBridge
    }

    func flush() {
        guard app != nil else { return }
        if entries.contains(where: { $0.until <= Date() }) { save() }
        for entry in entries where entry.pending && !sending.contains(entry.scope) {
            guard let bridge = bridge(entry) else { continue }
            sending.insert(entry.scope)
            Task { [weak self, weak bridge] in
                guard let self, let bridge else { self?.sending.remove(entry.scope); return }
                defer { self.sending.remove(entry.scope) }
                let scope = entry.scope.uuidString.lowercased()
                let path = DashboardPath.withProfile("/api/plugins/conduit_push/watch-tools/memory-off",
                                                     profile: entry.owner.profile, parameter: entry.parameter)
                let response = try? await bridge.requestJSON(path: path, method: "POST", body: ["memory_scope": scope],
                    timeoutMilliseconds: 4000, readsOnly: false, retriesDroppedRead: false) { [weak self] in
                        guard self?.bridge(entry) === bridge else { throw CancellationError() }
                    }
                guard let response, WatchMemoryRead.flag(response["ok"]), WatchMemoryRead.flag(response["revoked"]),
                      response["memory_scope"] as? String == scope,
                      let index = self.entries.firstIndex(where: { $0.scope == entry.scope }) else { return }
                self.entries[index].pending = false
                WatchVoiceLink.turnOffMemory(entry.scope, confirmed: true)
                self.save()
                if !self.entries.contains(where: { $0.pending }) { self.flush() }
            }
        }
        guard entries.contains(where: { $0.pending }) else {
            retrySeconds = 20
            retry?.cancel()
            retry = nil
            return
        }
        guard retry == nil else { return }
        // An unconfirmed or refused write isn't an acknowledgement. Back
        // off persistent failures; a reconnect still triggers a prompt flush.
        let wait = retrySeconds
        retrySeconds = min(300, wait * 2)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.retry = nil
            self?.flush()
        }
    }
}

extension AppState {
    func watchMemorySyncPending(_ mode: LiveVoiceModeName) -> Bool {
        let gateway = watchMemoryOutbox.offlineGateway(mode, profile: activeProfile)
        return watchMemoryOutbox.pending(key: mode.storageID + ":" + voicePreferencesKey(profile: activeProfile, gateway: gateway))
    }

    /// Off may come from a settings sheet still open from before sign-in
    /// expired. Do not write another dashboard's settings, or treat a missing
    /// entry in the generic disconnected namespace as already switched off.
    func disableOfflineWatchMemory(_ mode: LiveVoiceModeName) {
        guard let gateway = watchMemoryOutbox.offlineGateway(mode, profile: activeProfile) else { return }
        let key = voicePreferencesKey(profile: activeProfile, gateway: gateway)
        var preferences = loadVoiceProfilePreferences(profile: activeProfile, gateway: gateway)
        switch mode {
        case .geminiLive: preferences.geminiLiveMemory = nil
        case .qwenLive: preferences.qwenLiveMemory = nil
        case .grokLive: preferences.grokLiveMemory = nil
        case .gptLive: preferences.gptLiveMemory = nil
        case .localLive: return
        }
        persistVoiceProfilePreferences(preferences, profile: activeProfile, gateway: gateway)
        watchMemoryOutbox.disable(key: mode.storageID + ":" + key)
    }
}
