//
//  AppState+PlanLimits.swift
//  Conduit
//
//  Plan limits beside the chat (issue 3847): the provider quota Settings >
//  Usage shows, one tap from the composer. The Context sheet the ring opens
//  draws the chat's provider with each window and every other provider that
//  reports a quota on a line; the ring carries a dot when the chat's
//  provider is under a fifth left (orange) or limited (red). The same
//  `model.options` answer Settings > Usage and the Plan limits widget read,
//  kept in the same place, so a read on any of them serves the others.
//

import Foundation

/// The quota as last read, with the dashboard and profile it was read for:
/// another one's never shows under this one.
struct PlanLimitsRead: Equatable {
    let dashboardID: UUID?
    let profile: String
    /// Nil until an answer is in (only the kept one may be).
    let quotas: [ProviderQuota]?
    /// When it was last asked for, answered or not: the reads' pace.
    let askedAt: Date
}

extension AppState {
    /// The ring's reads: on the chat's open, a model change and a reply's
    /// start and end, no more often than this, since a provider's quota check
    /// can be rate-limited on the host.
    static let planLimitsRingMaxAge: TimeInterval = 5 * 60
    /// The sheet is opened to look: a read older than this goes again.
    static let planLimitsSheetMaxAge: TimeInterval = 30

    /// The dashboard and profile the chat on screen runs on: another
    /// combined dashboard's for a chat opened in place there.
    private var planLimitsOwnerOnScreen: (dashboardID: UUID?, profile: String) {
        if let farChat { return (farChat.dashboardID, farChat.profile) }
        return (activeDashboardID, activeProfile)
    }

    /// The quota for the chat on screen's dashboard and profile, or none.
    private var planLimitsQuotasOnScreen: [ProviderQuota] {
        let owner = planLimitsOwnerOnScreen
        guard let read = planLimits, read.dashboardID == owner.dashboardID, read.profile == owner.profile else { return [] }
        return read.quotas ?? []
    }

    /// The chat on screen's provider's quota first, then the others.
    var planLimitsOnScreen: (inUse: ProviderQuota?, others: [ProviderQuota]) {
        ProviderQuota.planLimits(planLimitsQuotasOnScreen, provider: chatRuntimeState.provider)
    }

    /// The ring's dot, with the line it stands for. ComposerInputs reads
    /// it, so an answer landing redraws the ring.
    var planAlertOnScreen: PlanAlertShown? {
        guard let inUse = planLimitsOnScreen.inUse, let summary = inUse.summary, let alert = summary.alert else { return nil }
        return PlanAlertShown(alert: alert, text: "\(inUse.title): \(ProviderQuotaLine.text(summary))")
    }

    /// Reads the chat on screen's quota unless it was asked for within
    /// `maxAge`: on its own dashboard's runtime for a chat opened in place
    /// from another combined dashboard, so its Hermes' quota shows there.
    /// The kept answer stands in at once; a failed read leaves what was
    /// shown. Settings > Usage's own reads land here too (loadProviderQuotas).
    func refreshPlanLimits(maxAge: TimeInterval) async {
        switch chatRuntimeRoute {
        case .inScope:
            guard isConnected else { return }
            await refreshPlanLimitsInScope(maxAge: maxAge)
        case .far(let runtime):
            await actAcrossAwaits(onRuntime: runtime) { await refreshPlanLimitsInScope(maxAge: maxAge) }
        case .unreachable:
            return
        }
    }

    /// For the dashboard and profile in scope: the one on screen, or a far
    /// chat's own.
    private func refreshPlanLimitsInScope(maxAge: TimeInterval) async {
        let dashboardID = activeDashboardID
        let profile = activeProfile
        let current = planLimits.flatMap { $0.dashboardID == dashboardID && $0.profile == profile ? $0 : nil }
        if let current, Date().timeIntervalSince(current.askedAt) < maxAge { return }
        // Asked for now, so the ring and the sheet opening together ask once.
        planLimits = PlanLimitsRead(dashboardID: dashboardID, profile: profile, quotas: current?.quotas ?? keptProviderQuotas(), askedAt: Date())
        _ = await loadProviderQuotas()
    }

    /// An answer `loadProviderQuotas` read for the dashboard and profile
    /// still in scope; another one's never replaces the chat on screen's.
    func notePlanLimitsAnswer(_ quotas: [ProviderQuota], dashboardID: UUID?, profile: String) {
        guard dashboardID == activeDashboardID, profile == activeProfile else { return }
        planLimits = PlanLimitsRead(dashboardID: dashboardID, profile: profile, quotas: quotas, askedAt: Date())
    }
}

/// The ring's dot and the line it stands for ("Anthropic: 16% left · resets 6:40 PM").
struct PlanAlertShown: Equatable {
    let alert: ProviderQuotaSummary.Alert
    let text: String
}

/// What the composer reads the ring's plan limits again on.
struct PlanLimitsReadKey: Equatable {
    let sessionID: String?
    let provider: String
    let running: Bool
    let connected: Bool
}
