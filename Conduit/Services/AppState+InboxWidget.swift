//
//  AppState+InboxWidget.swift
//  Conduit
//
//  The Inbox widget: Inbox feeds' unread reports on the Home Screen. The
//  widget reads the plugin's `GET /feeds/reports` itself, with a host pass
//  Conduit keeps for it while one is on the Home Screen
//  (InboxWidgetAccess), for each store the Inbox reads on the dashboard in
//  use and on the other combined dashboards it lists beside it (a pass for
//  each), so a report shows without Conduit running.
//

import Foundation
import WidgetKit

extension AppState {
    func reloadInboxWidget() {
        WidgetCenter.shared.reloadTimelines(ofKind: ConduitWidgetKind.inbox)
    }

    /// The stores the widget reads: the Inbox's on the dashboard in use
    /// (the profile in use, All's other profiles, each bot's).
    var inboxWidgetSources: [InboxWidgetSource] {
        feedSources.filter { $0.dashboardID == nil }.map { InboxWidgetSource(profile: $0.profile, label: $0.label) }
    }

    /// The other combined dashboards' stores the Inbox lists beside the
    /// one in use's, by dashboard, each named as the Inbox names it.
    var inboxWidgetOtherSources: [(dashboardID: UUID, sources: [InboxWidgetSource])] {
        var order: [UUID] = []
        var byDashboard: [UUID: [InboxWidgetSource]] = [:]
        for source in feedSources {
            guard let id = source.dashboardID, id != activeDashboardID else { continue }
            if byDashboard[id] == nil { order.append(id) }
            byDashboard[id, default: []].append(InboxWidgetSource(profile: source.profile, label: source.label))
        }
        return order.map { ($0, byDashboard[$0] ?? []) }
    }

    /// A pass for each other combined dashboard the Inbox lists, made
    /// through its kept connection; one that can't be made now (its
    /// connection let go, signed out) keeps the pass the widget already
    /// holds for the same stores, else is left out.
    private func inboxWidgetOthers(kept: InboxWidgetAccess?) async -> [InboxWidgetOtherDashboard] {
        var others: [InboxWidgetOtherDashboard] = []
        for (id, sources) in inboxWidgetOtherSources {
            if let bridge = keptDashboardRuntimes[id]?.bridge,
               let pass = await dashboardHostPass(bridge: bridge, dashboardID: id) {
                others.append(InboxWidgetOtherDashboard(dashboardID: id, sources: sources, pass: pass))
            } else if let held = kept?.others.first(where: { $0.dashboardID == id }) {
                others.append(InboxWidgetOtherDashboard(dashboardID: id, sources: sources, pass: held.pass))
            }
        }
        return others + inboxWidgetOthersHeldWhileAway(kept, listed: others)
    }

    /// The passes held for other combined dashboards the Inbox doesn't list
    /// now only because their connection was let go (a dropped socket, the
    /// background grace): still in the group, so the widget keeps reading
    /// them with the stores it had; left out of the group, removed or
    /// signed out of, they go (DeepSeek on #4844). A profile a connected
    /// copy of the same Hermes now reads (the screen's or a listed one) is
    /// left out of the held pass, so the widget doesn't show and count it
    /// twice; the held copy's other profiles stay (CodeRabbit on #4844).
    private func inboxWidgetOthersHeldWhileAway(
        _ kept: InboxWidgetAccess?, listed: [InboxWidgetOtherDashboard]
    ) -> [InboxWidgetOtherDashboard] {
        var taken: [InboxWidgetOtherDashboard] = []
        for held in kept?.others ?? [] {
            if let pass = inboxWidgetHeldPass(held, listed: listed + taken) { taken.append(pass) }
        }
        return taken
    }

    /// One held pass as the widget keeps it: nil when it goes, else with
    /// the profiles no connected copy of the same Hermes, nor an earlier
    /// held one, reads (DeepSeek on #4844).
    private func inboxWidgetHeldPass(
        _ held: InboxWidgetOtherDashboard, listed: [InboxWidgetOtherDashboard]
    ) -> InboxWidgetOtherDashboard? {
        guard !listed.contains(where: { $0.dashboardID == held.dashboardID }),
              held.dashboardID != activeDashboardID,
              keptDashboardRuntimes[held.dashboardID] == nil,
              isInCombinedGroup(held.dashboardID),
              isInCombinedGroup(activeDashboardID) else { return nil }
        let twins = combinedHermesTwins(of: held.dashboardID)
        var covered = Set(listed.filter { twins.contains($0.dashboardID) }.flatMap { $0.sources.map(\.profile) })
        if let active = activeDashboardID, twins.contains(active) {
            covered.formUnion(inboxWidgetSources.map(\.profile))
        }
        let sources = held.sources.filter { store in !covered.contains { Self.profilesMatch($0, store.profile) } }
        guard !sources.isEmpty else { return nil }
        return InboxWidgetOtherDashboard(dashboardID: held.dashboardID, sources: sources, pass: held.pass)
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
        let before = InboxWidgetKeychain.load()
        let others = await inboxWidgetOthers(kept: before?.dashboardID == dashboardID ? before : nil)
        guard dashboardSwitchGeneration == generation, activeDashboardID == dashboardID, supportsFeeds else { return }
        let access = InboxWidgetAccess(dashboardID: dashboardID, sources: inboxWidgetSources, pass: pass, others: others)
        guard InboxWidgetKeychain.save(access) else { return }
        // Another dashboard, other stores or a new sign-in: read again.
        if before?.dashboardID != dashboardID || before?.sources != access.sources
            || before?.pass.headers != pass.headers || before?.others != access.others {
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
        // Another dashboard's stores keep the pass held for that dashboard;
        // one newly listed waits for the next save to have a pass made.
        let listed = inboxWidgetOtherSources.compactMap { id, sources in
            kept.others.first { $0.dashboardID == id }.map {
                InboxWidgetOtherDashboard(dashboardID: id, sources: sources, pass: $0.pass)
            }
        }
        let others = listed + inboxWidgetOthersHeldWhileAway(kept, listed: listed)
        let access = InboxWidgetAccess(dashboardID: kept.dashboardID, sources: inboxWidgetSources, pass: kept.pass,
                                       others: others)
        // A pass for a newly listed one is made through its kept
        // connection, so only while it has one.
        let newlyListed = inboxWidgetOtherSources.contains { id, _ in
            !kept.others.contains { $0.dashboardID == id } && keptDashboardRuntimes[id]?.client.isConnected == true
        }
        if access != kept, InboxWidgetKeychain.save(access) { reloadInboxWidget() }
        if newlyListed { Task { await saveInboxWidgetAccess() } }
    }

    /// No feeds on the dashboard in use (the plugin said so), no Inbox
    /// widget, or `dashboardID` removed or signed out of: the widget can't
    /// read it any more and shows nothing of it (another combined
    /// dashboard's leaves the one in use's as it was).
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
        // Another combined dashboard the widget reads beside the one in
        // use: only it goes, its pass, rows and count.
        if let access, let dashboardID, access.dashboardID != dashboardID,
           access.others.contains(where: { $0.dashboardID == dashboardID }) {
            let left = InboxWidgetAccess(dashboardID: access.dashboardID, sources: access.sources, pass: access.pass,
                                         others: access.others.filter { $0.dashboardID != dashboardID })
            if InboxWidgetKeychain.save(left) {
                if let kept, kept.showing(left) { try? InboxWidgetStore.production?.write(kept.relabeled(left)) }
                changed = true
            }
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
        // Before the report waits: a guest's notification tapped earlier would drop it once it can be read.
        GuestApp.shared.standDownTap()
        PushNotificationService.shared.openFeedReportFromWidget(target)
    }
}
