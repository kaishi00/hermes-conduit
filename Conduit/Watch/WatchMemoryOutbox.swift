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

    init(_ app: AppState) {
        self.app = app
        let data = app.defaults.data(forKey: Self.storage) ?? Data()
        entries = ((try? JSONDecoder().decode([Entry].self, from: data)) ?? []).filter { $0.until > Date() }
    }

    func register(_ scope: UUID, owner: WatchDirectConnection, key: String, parameter: String, server: Bool = true) {
        // Grants live at most half an hour. Refresh on each renewal, with a
        // margin for a grant that is still being minted while Off arrives.
        let until = Date().addingTimeInterval(3600)
        if let index = entries.firstIndex(where: { $0.scope == scope }) {
            entries[index].until = until
            if server { entries[index].server = true }
        } else {
            entries.append(Entry(scope: scope, owner: owner, key: key, parameter: parameter, until: until, server: server))
        }
        save()
    }

    func known(_ scope: UUID) -> Bool { entries.contains { $0.scope == scope && $0.server } }

    func denied(_ scope: UUID) -> Bool { entries.contains { $0.scope == scope && $0.revoked } }

    func pending(key: String) -> Bool {
        entries.contains { $0.key == key && $0.pending && $0.until > Date() }
    }

    func disable(key: String) {
        for entry in entries where entry.key == key && !entry.revoked {
            disable(entry.scope)
        }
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
              entry.key.split(separator: ":", maxSplits: 1).last.map(String.init) == app.voicePreferencesKey(profile: entry.owner.profile, gateway: gateway) else { return nil }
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
                self.save()
            }
        }
        guard retry == nil, entries.contains(where: { $0.pending }) else { return }
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            self?.retry = nil
            self?.flush()
        }
    }
}

extension AppState {
    func watchMemorySyncPending(_ mode: LiveVoiceModeName) -> Bool {
        watchMemoryOutbox.pending(key: mode.storageID + ":" + voicePreferencesKey(profile: activeProfile))
    }
}
