//
//  AppState+NotificationClear.swift
//  Conduit
//
//  Cross-device notification clear on the iPhone (W11 wire contract,
//  section 3): a background `notifications.clear` push removes this
//  device's matching delivered notifications, and after an authoritative
//  Needs-you list read the delivered approval/question notifications no
//  longer listed are reconciled away. The Watch mirrors the iPhone's
//  Notification Center, so it needs no push or clear of its own.
//

import Foundation
import UserNotifications

@MainActor
extension AppState {
    /// Applies a background `notifications.clear` push. Returns whether any
    /// delivered notification was removed, so the background fetch reports
    /// `.newData` only when something changed.
    func handleNotificationClearPush(_ userInfo: [AnyHashable: Any]) async -> Bool {
        guard let clear = NotificationClearTarget.parse(from: userInfo),
              !clear.isMalformed, !clear.hasMalformedDashboardID else { return false }
        // A waiting clear can arrive with no delivered notification (for
        // example while the chat is open). Read the list independently of
        // Notification Center's result, but only for an explicitly named
        // saved dashboard the screen currently reads, or its known gateway.
        if isSceneActive {
            var dashboards = keptDashboardRuntimes.keys.filter { isInCombinedGroup($0) }
            if let dashboard = dashboardIDOnScreen { dashboards.append(dashboard) }
            var gateways: [UUID: Set<String>] = [:]
            for dashboard in dashboards where savedDashboardRegistry.dashboards.contains(where: { $0.id == dashboard }) {
                gateways[dashboard] = relayGatewayIDs(of: dashboard)
            }
            if NotificationClearTarget.requestsNeedsYouRefresh(from: userInfo, dashboardGateways: gateways) {
                scheduleNeedsYouRefreshAfterDecision()
            }
        }
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        guard !delivered.isEmpty else { return false }
        let records = PushNotificationService.e2eKeyStore.records()
        let removed = NotificationClear.identifiers(
            of: Self.deliveredNotificationEntries(delivered, records: records),
            clear: clear,
            activeDashboardID: activeDashboardID,
            savedDashboardIDs: savedDashboardRegistry.dashboards.map(\.id),
            activeDashboardGatewayIDs: activeDashboardID.map { relayGatewayIDs(of: $0) } ?? []
        )
        guard !removed.isEmpty else { return false }
        // The clear is content-free and names only the chat/room/request read
        // on the other device; a clear racing a brand-new alert for the same
        // chat is accepted (the wire contract has no alert ids to compare).
        center.removeDeliveredNotifications(withIdentifiers: removed)
        // Count the badge and rewrite the extension's ledger before the
        // background fetch completes, rather than leaving a detached task
        // that iOS may suspend with the app. refreshAppIconBadge persists
        // under its own background-task hold.
        await refreshAppIconBadge()
        return true
    }

    /// Foreground / launch fallback: after a successful Needs-you list read
    /// for `dashboardID`, removes delivered approval/question notifications
    /// whose wait is no longer listed for the profiles whose reads succeeded.
    /// The caller only invokes this after authoritative reads (never on a
    /// failed or cached-only list), and `profilesAreComplete` marks a pass
    /// that read every profile so legacy notifications without a profile
    /// note can be reconciled too.
    func reconcileWaitingNotifications(
        dashboardID: UUID?,
        profiles: Set<String>,
        items: [NeedsYouItem],
        profilesAreComplete: Bool,
        deliveredBefore: Date,
        savedDashboardIDs: [UUID]? = nil
    ) async {
        guard !profiles.isEmpty else { return }
        waitingReconcileDeliveredBeforeProbe?(deliveredBefore)
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        // Only notifications already delivered when the list read began are
        // judged by that list. One arriving while the read was in flight
        // belongs to the next read; clearing it here would make a brand-new
        // wait's alert disappear.
        let eligible = NotificationClear.itemsDeliveredAtOrBefore(delivered, deliveredBefore) { $0.date }
        guard !eligible.isEmpty else { return }
        let records = PushNotificationService.e2eKeyStore.records()
        let open: [NotificationClear.OpenWait] = items.compactMap { item in
            switch item.kind {
            case .approval:
                return NotificationClear.OpenWait(
                    profile: item.profile,
                    kind: .approval,
                    sessionIDs: item.sessionIDs
                )
            case .question:
                return NotificationClear.OpenWait(
                    profile: item.profile,
                    kind: .question,
                    sessionIDs: item.sessionIDs,
                    requestID: item.card?.requestID
                )
            case .workstream:
                // Workstream waits carry no approval/question notification.
                return nil
            }
        }
        let stale = NotificationClear.staleWaitingIdentifiers(
            of: Self.deliveredNotificationEntries(eligible, records: records),
            open: open,
            dashboardID: dashboardID,
            profiles: profiles,
            savedDashboardIDs: savedDashboardIDs ?? savedDashboardRegistry.dashboards.map(\.id),
            profilesAreComplete: profilesAreComplete,
            isAuthoritative: true
        )
        guard !stale.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: stale)
        scheduleAppIconBadgeRefresh()
    }

    /// The notifications of a profile's confirmations (conduit_present) it no
    /// longer waits on, here and on the Watch: answered on their panel or
    /// another device, run out or taken back (issue 5409). One delivered
    /// after the host was asked belongs to the next exchange.
    static func clearAnsweredConfirms(dashboardID: String, profile: String, waiting: Set<String>, askedAt: Date) async {
        let center = UNUserNotificationCenter.current()
        let delivered = NotificationClear.itemsDeliveredAtOrBefore(await center.deliveredNotifications(), askedAt) { $0.date }
        let answered = delivered.map(\.request).filter {
            // The notice that an answer didn't go carries its push.
            ReadChatHint.isAnsweredConfirm(ApprovalNotifications.notSentPush($0.content.userInfo) ?? $0.content.userInfo,
                                           dashboardID: dashboardID, profile: profile, waiting: waiting)
        }
        guard !answered.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: answered.map(\.identifier))
    }

    /// Delivered notifications as the matching rules read them: routing from
    /// the extension's note (or the push), the APNs thread id, and the
    /// clarify request id from the note or the decision card.
    private static func deliveredNotificationEntries(
        _ delivered: [UNNotification],
        records: [E2EKeyRecord]
    ) -> [NotificationClear.Delivered] {
        delivered.map { notification in
            let request = notification.request
            let userInfo = request.content.userInfo
            let note = ReadChatHint.read(userInfo)
            let target = PushNotificationService.readChatTarget(from: userInfo, records: records)
            let thread = request.content.threadIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let notedRequestID = (note?["decision_request"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Older extension notes lack `decision_request` and the note's
            // target carries no decision card, so recover the clarify request
            // id from the original push payload when it still verifies.
            let requestID = NotificationClear.decisionRequestID(
                noted: notedRequestID,
                target: target,
                originalTarget: { PushNotificationService.parseNotificationTarget(from: userInfo) }
            )
            return (
                identifier: request.identifier,
                target: target,
                threadID: thread.isEmpty ? nil : thread,
                decisionRequestID: requestID
            )
        }
    }
}
