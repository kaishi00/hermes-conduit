//
//  HermesInbox.swift
//  Conduit
//
//  Hermes scheduled-job Inbox (`cron/inbox.py`, `gateway/session_inbox.py`):
//  profile-scoped finished (and running) cron runs delivered with `--deliver inbox`,
//  with backend-authoritative read state (`last_read_at` watermark) shared across
//  Hermes Desktop, Web, and Conduit.
//

import Foundation

/// One scheduled-job result returned by Hermes' `inbox.list` RPC.
struct HermesInboxItem: Identifiable, Equatable, Sendable {
    let sessionID: String
    let jobID: String
    let jobName: String
    /// Delivery timestamp (Unix seconds from Hermes).
    let deliveredAt: Date
    let preview: String
    var unread: Bool
    /// True while the run session is still executing (`ended_at == nil` and not continued).
    /// Hermes refuses writes (`cron_session_read_only`) until the run finishes.
    let running: Bool

    var id: String { sessionID }

    var displayName: String {
        let trimmed = jobName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let fallback = jobID.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? sessionID : fallback
    }

    var trimmedPreview: String {
        preview.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decode(from dict: [String: Any]) -> HermesInboxItem? {
        guard let sessionID = (dict["session_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionID.isEmpty else {
            return nil
        }
        let jobID = (dict["job_id"] as? String) ?? ""
        let jobName = (dict["job_name"] as? String) ?? jobID
        let deliveredSeconds: Double
        if let d = dict["delivered_at"] as? Double {
            deliveredSeconds = d
        } else if let i = dict["delivered_at"] as? Int {
            deliveredSeconds = Double(i)
        } else if let n = dict["delivered_at"] as? NSNumber {
            deliveredSeconds = n.doubleValue
        } else {
            deliveredSeconds = 0
        }
        let preview = (dict["preview"] as? String) ?? ""
        let unread = (dict["unread"] as? Bool) ?? false
        let running = (dict["running"] as? Bool) ?? false
        return HermesInboxItem(
            sessionID: sessionID,
            jobID: jobID,
            jobName: jobName,
            deliveredAt: Date(timeIntervalSince1970: deliveredSeconds),
            preview: preview,
            unread: unread,
            running: running
        )
    }
}

/// Decoded payload of Hermes' `inbox.list` RPC.
struct HermesInboxListResponse: Equatable, Sendable {
    let items: [HermesInboxItem]
    let unreadCount: Int

    static let defaultLimit = 200

    static func decode(from value: AnyCodable) -> HermesInboxListResponse {
        guard let dict = value.anyValue as? [String: Any] else {
            return HermesInboxListResponse(items: [], unreadCount: 0)
        }
        let rawItems = (dict["items"] as? [Any]) ?? []
        let items = rawItems.compactMap { entry -> HermesInboxItem? in
            guard let itemDict = entry as? [String: Any] else { return nil }
            return HermesInboxItem.decode(from: itemDict)
        }
        let unreadCount: Int
        if let count = dict["unread_count"] as? Int {
            unreadCount = max(0, count)
        } else if let count = dict["unread_count"] as? Double {
            unreadCount = max(0, Int(count))
        } else {
            unreadCount = items.filter(\.unread).count
        }
        return HermesInboxListResponse(items: items, unreadCount: unreadCount)
    }
}

/// Pure, scope-isolated state for the active dashboard's Hermes Inbox.
/// Mirrors Hermes Desktop's `apps/desktop/src/store/inbox.ts`: optimistic
/// read/unread writes are held in `pendingWrites` so an in-flight `inbox.list`
/// response cannot repaint stale read state over an unconfirmed user toggle.
struct HermesInboxState: Equatable {
    /// Current `(dashboard, profile)` scope key.
    private(set) var scope: String = ""
    /// True once this dashboard answered `inbox.list`; false on `-32601` (older server).
    private(set) var available: Bool = false
    /// True once the current scope's first list landed.
    private(set) var loaded: Bool = false
    /// Non-nil when the current scope's first list failed (nothing to show yet).
    private(set) var loadError: String? = nil
    private(set) var items: [HermesInboxItem] = []
    private(set) var unreadCount: Int = 0
    /// `sessionID -> desired unread` for in-flight `inbox.read` writes.
    private(set) var pendingWrites: [String: Bool] = [:]

    static func scopeKey(dashboardID: UUID?, profile: String) -> String {
        let normalizedProfile = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(dashboardID?.uuidString ?? "")\u{0000}\(normalizedProfile.isEmpty ? "default" : normalizedProfile)"
    }

    /// Switches to a new `(dashboard, profile)` scope, dropping cached items
    /// and pending writes from the previous scope. Keeps `available` across
    /// profile switches on the same dashboard; resets `available` when switching
    /// dashboards (`resetAvailability: true`).
    mutating func enterScope(_ nextScope: String, resetAvailability: Bool = false) {
        if resetAvailability {
            available = false
        }
        guard scope != nextScope else { return }
        scope = nextScope
        items = []
        unreadCount = 0
        loaded = false
        loadError = nil
        pendingWrites = [:]
    }

    /// Applies an `inbox.list` response if it belongs to the live scope.
    mutating func applyList(_ response: HermesInboxListResponse, inScope targetScope: String) {
        guard scope == targetScope else { return }
        var adjustedUnread = response.unreadCount
        var merged: [HermesInboxItem] = []
        merged.reserveCapacity(response.items.count)

        var seenIDs = Set<String>()
        for var item in response.items {
            seenIDs.insert(item.sessionID)
            if let desiredUnread = pendingWrites[item.sessionID] {
                if item.unread == desiredUnread {
                    pendingWrites.removeValue(forKey: item.sessionID)
                } else {
                    adjustedUnread += desiredUnread ? 1 : -1
                    item.unread = desiredUnread
                }
            }
            merged.append(item)
        }
        // Prune pending writes for items no longer in the window.
        pendingWrites = pendingWrites.filter { seenIDs.contains($0.key) }

        items = merged
        unreadCount = max(0, adjustedUnread)
        available = true
        loaded = true
        loadError = nil
    }

    /// Records that the server does not implement `inbox.list` (`-32601`).
    mutating func applyUnsupported(inScope targetScope: String) {
        guard scope == targetScope else { return }
        available = false
        items = []
        unreadCount = 0
        loaded = false
        loadError = nil
        pendingWrites = [:]
    }

    /// Records a list load failure. After a landed list, transient failures
    /// keep the currently displayed items so the page doesn't blank out.
    mutating func applyError(_ message: String, inScope targetScope: String) {
        guard scope == targetScope else { return }
        if !loaded {
            loadError = message
        }
    }

    /// Optimistically marks a session read (`read == true`) or unread (`read == false`).
    /// Returns `true` if the item existed and its state changed.
    @discardableResult
    mutating func beginOptimisticRead(sessionID: String, read: Bool, inScope targetScope: String) -> Bool {
        guard scope == targetScope else { return false }
        let desiredUnread = !read
        guard let index = items.firstIndex(where: { $0.sessionID == sessionID }),
              items[index].unread != desiredUnread else {
            return false
        }
        items[index].unread = desiredUnread
        unreadCount = max(0, unreadCount + (desiredUnread ? 1 : -1))
        pendingWrites[sessionID] = desiredUnread
        return true
    }

    /// Confirms an optimistic write succeeded.
    mutating func confirmOptimisticRead(sessionID: String, unread: Bool, inScope targetScope: String) {
        guard scope == targetScope else { return }
        if pendingWrites[sessionID] == unread {
            pendingWrites.removeValue(forKey: sessionID)
        }
    }

    /// Rolls back a failed optimistic write if the scope is still live and no
    /// newer write superseded it.
    mutating func rollbackOptimisticRead(sessionID: String, read: Bool, inScope targetScope: String) {
        guard scope == targetScope else { return }
        let desiredUnread = !read
        guard pendingWrites[sessionID] == desiredUnread else { return }
        pendingWrites.removeValue(forKey: sessionID)
        if let index = items.firstIndex(where: { $0.sessionID == sessionID }),
           items[index].unread == desiredUnread {
            items[index].unread = read
            unreadCount = max(0, unreadCount + (read ? 1 : -1))
        }
    }

    /// True if `sessionID` is a known Inbox item that is still running on the server.
    func isRunningSession(_ sessionID: String?) -> Bool {
        guard let sessionID, !sessionID.isEmpty else { return false }
        return items.contains { $0.sessionID == sessionID && $0.running }
    }
}
