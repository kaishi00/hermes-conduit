//
//  NotificationClear.swift
//  Conduit
//
//  Cross-device notification clear (W11 wire contract, section 3): a
//  content-free background `notifications.clear` push names the chats,
//  rooms or clarify request whose notifications another device just read
//  or settled. This file holds the pure matching rules, shared by the
//  background push handler and the foreground / launch Needs-you
//  reconciliation, so they can be tested without UIKit or a notification
//  center.
//

import Foundation

/// The content-free clear carried by a relay background push's
/// `conduit.clear` dictionary, plus the routing it arrived under.
struct NotificationClearTarget: Equatable {
    enum Kind: String, Equatable {
        case completion
        case waiting
    }

    let kind: Kind?
    let sessionIDs: Set<String>
    let chat: String?
    let slot: String?
    let requestID: String?
    let roomID: String?
    /// The `aps.thread-id` the relay scoped the clear (and the matching
    /// alert pushes) to, e.g. from an E2E pairing's thread token or slot.
    let thread: String?
    let dashboardID: UUID?
    let hasMalformedDashboardID: Bool
    let gatewayID: String?
    /// A field failed the wire contract's validation or lacked any
    /// identifier: the clear matches nothing.
    let isMalformed: Bool

    /// The top-level routing stub says this background push is a clear.
    static func isClearPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        (userInfo["conduit"] as? [String: Any])?["type"] as? String == NotificationClear.pushType
    }

    /// Parses the background clear push. Clear pushes are plaintext and
    /// content-free; only the top-level `conduit` routing is read.
    static func parse(from userInfo: [AnyHashable: Any]) -> NotificationClearTarget? {
        guard let routing = userInfo["conduit"] as? [String: Any],
              routing["type"] as? String == NotificationClear.pushType,
              let clear = routing["clear"] as? [String: Any] else { return nil }
        return parse(routing: routing, clear: clear)
    }

    /// A foreground wait refresh is a read hint, not notification-clear
    /// authority. Only a well-formed waiting clear naming a known dashboard
    /// or gateway in the screen's read scope may wake it. An explicit but
    /// mismatched identity never falls back to another dashboard or to the
    /// older unscoped clear rules used for delivered notifications.
    static func requestsNeedsYouRefresh(
        from userInfo: [AnyHashable: Any],
        dashboardGateways: [UUID: Set<String>]
    ) -> Bool {
        guard let routing = userInfo["conduit"] as? [String: Any],
              ["dashboard_id", "gateway_id"].allSatisfy({ routing[$0] == nil || routing[$0] is String }),
              let clear = parse(from: userInfo), clear.kind == .waiting,
              !clear.isMalformed, !clear.hasMalformedDashboardID else { return false }
        if let dashboard = clear.dashboardID {
            guard let gateways = dashboardGateways[dashboard] else { return false }
            return clear.gatewayID.map { gateways.contains($0) } ?? true
        }
        guard let gateway = clear.gatewayID else { return false }
        return dashboardGateways.values.contains { $0.contains(gateway) }
    }

    private static func parse(routing: [String: Any], clear: [String: Any]) -> NotificationClearTarget {
        var malformed = false

        let rawKind = (clear["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = rawKind.flatMap(Kind.init(rawValue:))
        if kind == nil { malformed = true }

        var sessionIDs: Set<String> = []
        if let value = clear["session_ids"] {
            // The plugin always emits a `session_ids` array, empty for a
            // request-only or room-only clear; an empty array is valid as
            // long as another identifier names something to clear.
            if let list = value as? [String], list.count <= 16 {
                for raw in list {
                    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleaned.isEmpty { malformed = true } else { sessionIDs.insert(cleaned) }
                }
            } else {
                malformed = true
            }
        }

        func cleanField(_ key: String, pattern: String? = nil) -> String? {
            guard let value = clear[key] else { return nil }
            guard let raw = value as? String else {
                malformed = true
                return nil
            }
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else {
                malformed = true
                return nil
            }
            if let pattern, cleaned.range(of: pattern, options: .regularExpression) == nil {
                malformed = true
                return nil
            }
            return cleaned
        }

        let chat = cleanField("chat")
        let slot = cleanField("slot", pattern: "^[0-9a-f]{16}$")
        let requestID = cleanField("request_id", pattern: "^[A-Za-z0-9_-]{4,128}$")
        let roomID = cleanField("room", pattern: "^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$")
        let thread = cleanField("thread")

        // The relay stamps these as it does on alert pushes. A malformed
        // dashboard identity fails closed; a blank one is legacy unscoped.
        let rawDashboard = (routing["dashboard_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dashboardID: UUID?
        let hasMalformedDashboardID: Bool
        if rawDashboard.isEmpty {
            dashboardID = nil
            hasMalformedDashboardID = false
        } else if let uuid = UUID(uuidString: rawDashboard) {
            dashboardID = uuid
            hasMalformedDashboardID = false
        } else {
            dashboardID = nil
            hasMalformedDashboardID = true
        }
        let rawGateway = (routing["gateway_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let gatewayID = rawGateway.isEmpty ? nil : rawGateway

        // At least one identifier must remain to match anything. A clear
        // with only a thread still matches that thread.
        if sessionIDs.isEmpty, chat == nil, slot == nil, requestID == nil, roomID == nil, thread == nil {
            malformed = true
        }

        return NotificationClearTarget(
            kind: kind,
            sessionIDs: sessionIDs,
            chat: chat,
            slot: slot,
            requestID: requestID,
            roomID: roomID,
            thread: thread,
            dashboardID: dashboardID,
            hasMalformedDashboardID: hasMalformedDashboardID,
            gatewayID: gatewayID,
            isMalformed: malformed
        )
    }
}

/// Pure matching for `notifications.clear` pushes and the Needs-you
/// foreground reconciliation.
enum NotificationClear {
    static let pushType = "notifications.clear"
    static let reportPath = "/api/plugins/conduit_push/notifications/clear"
    static let reportTimeoutMilliseconds = 4_000

    /// Only these notifications are completions; waiting clears never touch
    /// them, and completion clears never touch approvals/questions/calls.
    static let completionTypes: Set<String> = ["response.ready", "turn.failed", "background_task.finished"]
    static let waitingTypes: Set<String> = ["approval.needed", "input.needed"]

    /// A delivered notification's routing target, its `aps.thread-id` and
    /// the clarify request id noted on it (or carried by its decision card).
    typealias Delivered = (
        identifier: String,
        target: ConduitNotificationTarget?,
        threadID: String?,
        decisionRequestID: String?
    )

    /// A wait the current authoritative Needs-you list still names.
    struct OpenWait: Equatable {
        enum Kind: String, Equatable {
            case approval
            case question
        }

        let profile: String
        let kind: Kind
        let sessionIDs: Set<String>
        let requestID: String?

        init(profile: String, kind: Kind, sessionIDs: some Sequence<String>, requestID: String? = nil) {
            self.profile = profile
            self.kind = kind
            self.sessionIDs = Set(sessionIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            let trimmed = requestID?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                self.requestID = trimmed
            } else {
                self.requestID = nil
            }
        }
    }

    /// Reconciles only notifications delivered at or before `cutoff`. A
    /// notification delivered while a list read is in flight belongs to the
    /// next read: clearing it against a list that predates it could remove
    /// an alert that just arrived.
    static func itemsDeliveredAtOrBefore<T>(_ items: [T], _ cutoff: Date, date: (T) -> Date) -> [T] {
        items.filter { date($0) <= cutoff }
    }

    /// The clarify request id for a delivered question: the extension note's
    /// first, then the routing target's decision, then (for older notes that
    /// didn't record it) the still-recoverable original push payload.
    static func decisionRequestID(
        noted: String?,
        target: ConduitNotificationTarget?,
        originalTarget: () -> ConduitNotificationTarget?
    ) -> String? {
        if let noted = noted?.trimmingCharacters(in: .whitespacesAndNewlines), !noted.isEmpty {
            return noted
        }
        if let requestID = target?.decisionRequestID, !requestID.isEmpty {
            return requestID
        }
        if let requestID = originalTarget()?.decisionRequestID, !requestID.isEmpty {
            return requestID
        }
        return nil
    }

    /// Dedupes chat-read reports per chat-open: dashboard, profile and the
    /// sorted session ids.
    static func chatReportKey(dashboardID: UUID, profile: String, sessionIDs: [String]) -> String {
        "chat|\(dashboardID.uuidString)|\(profile)|\(sessionIDs.sorted().joined(separator: ","))"
    }

    /// Dedupes room-read reports per room-open separately from chat reads.
    static func roomReportKey(dashboardID: UUID, profile: String, roomID: String) -> String {
        "room|\(dashboardID.uuidString)|\(profile)|\(roomID)"
    }

    /// The chat read report body posted to `/notifications/clear`.
    static func chatReadReportBody(sessionIDs: [String]) -> [String: Any] {
        [
            "session_ids": sessionIDs,
            "kind": NotificationClearTarget.Kind.completion.rawValue,
        ]
    }

    /// The room read report body posted to `/notifications/clear`.
    static func roomReadReportBody(roomID: String) -> [String: Any] {
        [
            "kind": NotificationClearTarget.Kind.completion.rawValue,
            "room": roomID,
        ]
    }

    /// Whether a Needs-you read pass may still assign its result and
    /// reconcile notifications. A dashboard switch, reset, replaced bridge
    /// or backgrounded scene invalidates the pass; its old list must never
    /// reconcile the newly active/reset list's notifications.
    static func readIsStillCurrent(
        isSceneActive: Bool,
        dashboardMatches: Bool,
        runtimeMatches: Bool,
        superseded: Bool = false
    ) -> Bool {
        isSceneActive && !superseded && dashboardMatches && runtimeMatches
    }

    /// The delivered notification identifiers a clear push removes.
    static func identifiers(
        of delivered: [Delivered],
        clear: NotificationClearTarget,
        activeDashboardID: UUID?,
        savedDashboardIDs: [UUID],
        activeDashboardGatewayIDs: Set<String>
    ) -> [String] {
        guard !clear.isMalformed, !clear.hasMalformedDashboardID, let kind = clear.kind else { return [] }
        return delivered.compactMap { entry in
            guard let target = entry.target, !target.hasMalformedDashboardID else { return nil }
            guard clearOwns(
                target: target,
                clear: clear,
                activeDashboardID: activeDashboardID,
                savedDashboardIDs: savedDashboardIDs,
                activeDashboardGatewayIDs: activeDashboardGatewayIDs
            ) else { return nil }
            let type = target.type ?? ""
            switch kind {
            case .completion:
                guard completionTypes.contains(type), target.decision == nil, target.call == nil else { return nil }
                if matchesChatOrRoom(entry, target: target, clear: clear) { return entry.identifier }
                if let thread = clear.thread, let deliveredThread = entry.threadID, !deliveredThread.isEmpty,
                   deliveredThread == thread { return entry.identifier }
                return nil
            case .waiting:
                guard waitingTypes.contains(type) else { return nil }
                if let requestID = clear.requestID {
                    // Only the question that request names: never a newer
                    // question, approval, or anything else in the chat.
                    // assignedNotificationEntries folds the original payload's
                    // id into entry.decisionRequestID; the target fallback
                    // serves hand-built test entries only.
                    let deliveredRequest = entry.decisionRequestID ?? target.decision?.requestID
                    return deliveredRequest == requestID ? entry.identifier : nil
                }
                if matchesChatOrRoom(entry, target: target, clear: clear) { return entry.identifier }
                if let thread = clear.thread, let deliveredThread = entry.threadID, deliveredThread == thread {
                    return entry.identifier
                }
                return nil
            }
        }
    }

    /// Whether the notification's thread, session ids or room match the
    /// clear's chat identifiers. `slot` matches only through `thread`, as
    /// its alert push's thread was built from the same slot seed.
    private static func matchesChatOrRoom(
        _ entry: Delivered,
        target: ConduitNotificationTarget,
        clear: NotificationClearTarget
    ) -> Bool {
        let rawIDs: [String?] = [target.sessionId, target.durableSessionID]
        var targetIDs: Set<String> = []
        for raw in rawIDs {
            guard let raw else { continue }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { targetIDs.insert(value) }
        }
        if !targetIDs.isDisjoint(with: clear.sessionIDs) { return true }
        if let chat = clear.chat, targetIDs.contains(chat) { return true }
        if let room = clear.roomID, let targetRoom = target.roomID, room == targetRoom { return true }
        return false
    }

    /// Dashboard/gateway ownership for a clear push. A clear with a
    /// dashboard/gateway may only remove notifications belonging to it;
    /// unknown or malformed identities never match, and a legacy unscoped
    /// notification matches only when the clear names the one saved
    /// dashboard. A clear naming neither falls back to the read-clear
    /// ownership rule against the active dashboard.
    private static func clearOwns(
        target: ConduitNotificationTarget,
        clear: NotificationClearTarget,
        activeDashboardID: UUID?,
        savedDashboardIDs: [UUID],
        activeDashboardGatewayIDs: Set<String>
    ) -> Bool {
        if clear.hasMalformedDashboardID || target.hasMalformedDashboardID { return false }
        // Both naming a gateway: they must be the same pairing host.
        if let clearGateway = clear.gatewayID, let targetGateway = target.relayGatewayID,
           clearGateway != targetGateway { return false }

        if let clearDashboard = clear.dashboardID {
            // The clear's dashboard must be saved on this phone.
            guard savedDashboardIDs.contains(clearDashboard) else { return false }
            if let targetDashboard = target.dashboardID {
                return targetDashboard == clearDashboard
            }
            // Notifications from before dashboard scoping match only when
            // the clear names the one saved dashboard.
            return savedDashboardIDs.count == 1
        }

        if let clearGateway = clear.gatewayID {
            if let targetGateway = target.relayGatewayID {
                return targetGateway == clearGateway
            }
            // Target has no gateway to compare: legacy only, with at most
            // one saved dashboard.
            return savedDashboardIDs.count <= 1
                && (target.dashboardID == nil || target.dashboardID == savedDashboardIDs.first)
        }

        // Legacy clear carrying neither dashboard nor gateway: same
        // fail-closed ownership as read-clear.
        if savedDashboardIDs.count <= 1 {
            if let targetDashboard = target.dashboardID {
                return savedDashboardIDs.contains(targetDashboard) || targetDashboard == activeDashboardID
            }
            return true
        }
        if activeDashboardID != nil, let targetGateway = target.relayGatewayID,
           activeDashboardGatewayIDs.contains(targetGateway) {
            return true
        }
        return false
    }

    /// Delivered approval/question notifications whose wait is no longer in
    /// the authoritative Needs-you list for `dashboardID` and the covered
    /// `profiles`. Approval waits match by kind + session id, questions by
    /// their clarify request id (or, when either id is missing, conservatively
    /// by session id so an unanswered question keeps its notification).
    /// Notifications from other dashboards or uncovered profiles are left
    /// alone; an unavailable or non-authoritative list clears nothing.
    static func staleWaitingIdentifiers(
        of delivered: [Delivered],
        open: [OpenWait],
        dashboardID: UUID?,
        profiles: Set<String>,
        savedDashboardIDs: [UUID] = [],
        profilesAreComplete: Bool = true,
        isAuthoritative: Bool = true
    ) -> [String] {
        guard isAuthoritative, !profiles.isEmpty else { return [] }
        let covered = Set(profiles.map { normalizedProfile($0) }).filter { !$0.isEmpty }

        return delivered.compactMap { entry in
            guard let target = entry.target, !target.hasMalformedDashboardID else { return nil }
            let type = target.type ?? ""
            guard waitingTypes.contains(type) else { return nil }
            guard belongsToListDashboard(
                target: target,
                dashboardID: dashboardID,
                savedDashboardIDs: savedDashboardIDs
            ) else { return nil }

            let targetProfile = normalizedProfile(target.profile ?? "")
            if targetProfile.isEmpty {
                // The extension's note carries no profile. Only clear it
                // when every profile of the dashboard was read cleanly.
                guard profilesAreComplete else { return nil }
            } else {
                guard covered.contains(targetProfile) else { return nil }
            }

            let notificationKind: OpenWait.Kind = type == "approval.needed" ? .approval : .question
            let rawIDs: [String?] = [target.sessionId, target.durableSessionID]
            let targetIDs = Set(rawIDs.compactMap { raw -> String? in
                guard let raw else { return nil }
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            })
            // deliveredNotificationEntries folds the original payload's id into
            // entry.decisionRequestID; the target fallback serves hand-built
            // test entries only.
            let requestID = entry.decisionRequestID ?? target.decision?.requestID

            let stillOpen = open.contains { wait in
                guard wait.kind == notificationKind else { return false }
                if !targetProfile.isEmpty, normalizedProfile(wait.profile) != targetProfile { return false }
                switch notificationKind {
                case .approval:
                    return !wait.sessionIDs.isDisjoint(with: targetIDs)
                case .question:
                    // Only prove a question gone when its request id is known
                    // and differs from every open question wait. An older
                    // extension note or plugin row can lack the id: when
                    // either side is missing, a same-session open question is
                    // uncertain, so preserve the notification.
                    if let waitRequest = wait.requestID, let requestID {
                        return waitRequest == requestID
                    }
                    return !wait.sessionIDs.isDisjoint(with: targetIDs)
                }
            }
            return stillOpen ? nil : entry.identifier
        }
    }

    private static func belongsToListDashboard(
        target: ConduitNotificationTarget,
        dashboardID: UUID?,
        savedDashboardIDs: [UUID]
    ) -> Bool {
        guard let dashboardID else {
            // No dashboard read: only unscoped notifications can belong to it.
            return target.dashboardID == nil
        }
        if let targetDashboard = target.dashboardID {
            return targetDashboard == dashboardID
        }
        // Legacy unscoped notification belongs to the one saved dashboard.
        return savedDashboardIDs.count <= 1
            && (savedDashboardIDs.isEmpty || savedDashboardIDs.contains(dashboardID))
    }

    private static func normalizedProfile(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
