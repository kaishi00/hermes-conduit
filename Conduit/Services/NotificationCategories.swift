import UserNotifications

/// Conduit's notification categories, registered together: each
/// registration replaces the whole set, so it carries every category. At
/// launch and when the app's language changes, so their buttons read in it.
enum NotificationCategories {
    static func register(center: UNUserNotificationCenter = .current()) {
        center.setNotificationCategories([
            HermesCallNotifications.category(), HermesCallNotifications.missedCategory(), PulseNotifications.category(),
            ApprovalNotifications.category(showingCommand: true), ApprovalNotifications.category(showingCommand: false),
            ChatReplyNotifications.category(), GuestRingNotifications.category()
        ])
    }
}

extension ChatReplyNotifications {
    /// A finished reply's category: Reply, which takes text and opens
    /// Conduit at the chat to send it there (issue 3607).
    static func category() -> UNNotificationCategory {
        let reply = UNTextInputNotificationAction(
            identifier: replyActionIdentifier,
            title: AppLocalization.string("Reply"),
            options: [.foreground],
            textInputButtonTitle: AppLocalization.string("Send"),
            textInputPlaceholder: AppLocalization.string("Message")
        )
        return UNNotificationCategory(identifier: categoryIdentifier, actions: [reply], intentIdentifiers: [], options: [])
    }
}

extension PulseNotifications {
    /// A Pulse push's category: Quiet for today, done in the background
    /// (ConduitAppDelegate). The extension gives it to a verified Pulse push
    /// from a dashboard whose plugin takes it.
    static func category() -> UNNotificationCategory {
        let quiet = UNNotificationAction(identifier: quietTodayActionIdentifier,
                                         title: AppLocalization.string("Quiet for today"), options: [])
        return UNNotificationCategory(identifier: categoryIdentifier, actions: [quiet], intentIdentifiers: [], options: [])
    }

    /// When Quiet for today couldn't be done from the background (no
    /// connection in time, or the push is from another dashboard): a
    /// notification saying so, whose tap tries again with Conduit open.
    static func retryRequest(target: PulseQuietTarget?) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.string("Pulse isn't quiet yet", table: .notifications)
        content.body = AppLocalization.string("Tap to try again in Conduit.", table: .notifications)
        content.threadIdentifier = "pulse"
        var userInfo: [String: String] = [:]
        if let dashboard = target?.dashboardID { userInfo[retryDashboardKey] = dashboard }
        if let gateway = target?.gatewayID { userInfo[retryGatewayKey] = gateway }
        content.userInfo = userInfo
        // One at a time: a second failure replaces the first.
        return UNNotificationRequest(identifier: retryIdentifier, content: content, trigger: nil)
    }

    /// After a try with Conduit open (a retry's tap, or the one waiting for
    /// a call) that didn't make Pulse quiet: the retry notification again,
    /// unless this try is now waiting for another call, which says so itself.
    @MainActor
    static func sayNotQuiet(_ quiet: Bool, target: PulseQuietTarget) async {
        guard !quiet, PushNotificationService.shared.pendingPulseQuiet != target else { return }
        try? await UNUserNotificationCenter.current().add(retryRequest(target: target))
    }

    /// Where a retry notification tries again; nil when the push it came
    /// from couldn't be read.
    static func retryTarget(_ userInfo: [AnyHashable: Any]) -> PulseQuietTarget? {
        let dashboard = userInfo[retryDashboardKey] as? String
        let gateway = userInfo[retryGatewayKey] as? String
        guard dashboard != nil || gateway != nil else { return nil }
        return PulseQuietTarget(dashboardID: dashboard, gatewayID: gateway)
    }
}

extension ApprovalNotifications {
    /// An approval push's category (issue 3548): Approve (once, after the
    /// phone is unlocked) only when the push shows the command; Reject and
    /// Review always. Approve and Reject are answered in the background
    /// (ConduitAppDelegate); Review opens the approval as a tap does.
    static func category(showingCommand: Bool) -> UNNotificationCategory {
        let approve = UNNotificationAction(identifier: approveActionIdentifier, title: AppLocalization.string("Approve"),
                                           options: [.authenticationRequired])
        let reject = UNNotificationAction(identifier: rejectActionIdentifier, title: AppLocalization.string("Reject"),
                                          options: [.destructive])
        let review = UNNotificationAction(identifier: reviewActionIdentifier, title: AppLocalization.string("Review"),
                                          options: [.foreground])
        return UNNotificationCategory(
            identifier: showingCommand ? categoryIdentifier : rejectOnlyCategoryIdentifier,
            actions: showingCommand ? [approve, reject, review] : [reject, review],
            intentIdentifiers: [], options: []
        )
    }
}
