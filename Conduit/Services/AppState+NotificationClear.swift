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
        center.removeDeliveredNotifications(withIdentifiers: removed)
        scheduleAppIconBadgeRefresh()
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
        savedDashboardIDs: [UUID]? = nil
    ) async {
        guard !profiles.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        guard !delivered.isEmpty else { return }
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
            of: Self.deliveredNotificationEntries(delivered, records: records),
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
            let requestID: String?
            if let notedRequestID, !notedRequestID.isEmpty {
                requestID = notedRequestID
            } else {
                requestID = target?.decisionRequestID
            }
            return (
                identifier: request.identifier,
                target: target,
                threadID: thread.isEmpty ? nil : thread,
                decisionRequestID: requestID
            )
        }
    }
}
