//
//  AppState+InboxWidget.swift
//  Conduit
//
//  The Inbox widget: Inbox feeds' unread reports on the Home Screen. The
//  widget reads the plugin's `GET /feeds/reports` itself, with a host pass
//  Conduit keeps for it while one is on the Home Screen
//  (InboxWidgetAccess), for each store the Inbox reads on the dashboard in
//  use, so a report shows without Conduit running.
//

import Foundation
import WidgetKit

extension AppState {
    func reloadInboxWidget() {
        WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.inbox)
    }

    /// The stores the widget reads: the Inbox's on the dashboard in use
    /// (the profile in use, All's other profiles, each bot's). Another
    /// combined dashboard's would need a pass of its own, so the widget
    /// keeps to this one's, as the Pulse widget does.
    var inboxWidgetSources: [InboxWidgetSource] {
        feedSources.filter { $0.dashboardID == nil }.map { InboxWidgetSource(profile: $0.profile, label: $0.label) }
    }

    /// Keeps what the widget reads with current: the dashboard in use, its
    /// stores and a host pass for it. Only while an Inbox widget is on the
    /// Home Screen and the plugin has said it keeps feeds here; otherwise the
    /// item goes, and so does what the widget showed. At each connect, each
    /// return to the screen, each profile change and when a native
    /// sign-in's token rotates.
    func saveInboxWidgetAccess() async {
        guard let dashboardID = activeDashboardID else { return }
        // A sign-out while the pass is made leaves it unsaved.
        let generation = dashboardSwitchGeneration
        // Another dashboard is in use now: the widget stops reading the old
        // one's before this one's pass is ready.
        if let kept = InboxWidgetKeychain.load(), kept.dashboardID != dashboardID {
            removeInboxWidget(dashboardID: kept.dashboardID)
        }
        guard let bridge = dashboardTicketBridge, notifierPlugin.state != .unknown else { return }
        let installed = supportsFeeds ? await installedWidgetKinds()?.contains(ConduitWidgetKind.inbox) : false
        // WidgetKit couldn't list the widgets: what the widget has stays.
        guard let installed else { return }
        guard installed else {
            removeInboxWidget()
            return
        }
        guard let pass = await dashboardHostPass(bridge: bridge, dashboardID: dashboardID),
              dashboardSwitchGeneration == generation, activeDashboardID == dashboardID, supportsFeeds else { return }
        let access = InboxWidgetAccess(dashboardID: dashboardID, sources: inboxWidgetSources, pass: pass)
        let before = InboxWidgetKeychain.load()
        guard InboxWidgetKeychain.save(access) else { return }
        // Another dashboard, other stores or a new sign-in: read again.
        if before?.dashboardID != dashboardID || before?.sources != access.sources
            || before?.pass.headers != pass.headers {
            reloadInboxWidget()
        }
    }

    /// Brings the widget's stores in step with the Inbox's the moment they
    /// change (All turned on or off, a profile left out, a bot added or
    /// gone, a store renamed), with the pass it holds for the same
    /// dashboard, before any network: a store left out is read no more, and
    /// a read of the old list in flight isn't shown (InboxWidgetFeed's
    /// stillShows). The plugin no longer keeping feeds takes the pass away.
    func syncInboxWidgetSources() {
        guard let kept = InboxWidgetKeychain.load(), kept.dashboardID == activeDashboardID,
              notifierPlugin.state != .unknown else { return }
        guard supportsFeeds else {
            removeInboxWidget()
            return
        }
        let access = InboxWidgetAccess(dashboardID: kept.dashboardID, sources: inboxWidgetSources, pass: kept.pass)
        if access.sources != kept.sources, InboxWidgetKeychain.save(access) { reloadInboxWidget() }
    }

    /// No feeds on the dashboard in use (the plugin said so), no Inbox
    /// widget, or `dashboardID` removed or signed out of: the widget can't
    /// read it any more and shows nothing of it.
    func removeInboxWidget(dashboardID: UUID? = nil) {
        let access = InboxWidgetKeychain.load()
        let kept = InboxWidgetStore.production?.read()
        var changed = false
        if let access, dashboardID == nil || access.dashboardID == dashboardID {
            InboxWidgetKeychain.clear()
            changed = true
        }
        if let kept, dashboardID == nil || kept.dashboardID == dashboardID, InboxWidgetStore.production?.remove() == true {
            changed = true
        }
        if changed { reloadInboxWidget() }
    }

    /// The widget's tap on a report: it opens as the report's push does, on
    /// its dashboard and profile (switching there first when that's another
    /// dashboard), marked read then, and the widget reads again;
    /// one tapped before Hermes connects waits for it, as a push's tap does.
    func openInboxFromWidget(_ link: InboxWidgetLink) {
        // Ask Which Dashboard at Launch: the tap names the dashboard, as the
        // Pulse widget's does.
        releaseLaunchDashboardChoice(for: "the Inbox widget")
        let target = FeedReportTarget(feedID: link.feedID, reportID: link.reportID, profile: link.profile,
                                      dashboardID: link.dashboardID)
        PushNotificationService.shared.openFeedReportFromWidget(target)
    }
}
