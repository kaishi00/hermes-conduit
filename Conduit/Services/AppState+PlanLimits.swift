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

/// The dashboard and profile a quota is read for: another one's never
/// shows under this one.
struct PlanLimitsOwner: Hashable {
    let dashboardID: UUID?
    let profile: String
}

/// The quota as last read for one dashboard and profile.
struct PlanLimitsRead: Equatable {
    /// Nil until an answer is in (only the kept one may be), and after
    /// Delete Saved Chats took the one shown (`askedAt` kept for the pace).
    let quotas: [ProviderQuota]?
    /// When it was last asked for, answered or not: the reads' pace.
    let askedAt: Date
}

extension AppState {
    /// The ring's reads: on the chat's open, a provider change and a reply's
    /// start and end, no more often than this, since a provider's quota check
    /// can be rate-limited on the host.
    static let planLimitsRingMaxAge: TimeInterval = 5 * 60
    /// The sheet is opened to look: a read older than this goes again.
    static let planLimitsSheetMaxAge: TimeInterval = 30

    /// The dashboard and profile the chat on screen runs on: another
    /// combined dashboard's for a chat opened in place there.
    var planLimitsOwnerOnScreen: PlanLimitsOwner {
        if let farChat { return PlanLimitsOwner(dashboardID: farChat.dashboardID, profile: farChat.profile) }
        return PlanLimitsOwner(dashboardID: activeDashboardID, profile: activeProfile)
    }

    /// The dashboard and profile in scope: the one on screen, or a far
    /// chat's own inside its runtime's scope.
    var planLimitsOwnerInScope: PlanLimitsOwner {
        PlanLimitsOwner(dashboardID: activeDashboardID, profile: activeProfile)
    }

    /// The quota for the chat on screen's dashboard and profile, or none.
    private var planLimitsQuotasOnScreen: [ProviderQuota] {
        planLimits[planLimitsOwnerOnScreen]?.quotas ?? []
    }

    /// The chat on screen's provider's quota first, then the others.
    /// Another provider is listed only with a line to draw (one with no
    /// quota reported yet isn't), so the card never shows empty.
    var planLimitsOnScreen: (inUse: ProviderQuota?, others: [ProviderQuota]) {
        let plan = ProviderQuota.planLimits(planLimitsQuotasOnScreen, provider: chatRuntimeState.provider)
        return (plan.inUse, plan.others.filter { $0.summary != nil })
    }

    /// The ring's dot, with the line it stands for. ComposerInputs reads
    /// it, so an answer landing redraws the ring.
    var planAlertOnScreen: PlanAlertShown? {
        Self.planAlert(planLimitsOnScreen.inUse)
    }

    /// The ring's dot for a chat followed beside the one on screen: its
    /// provider's quota as last read for its dashboard and profile. The
    /// pane asks for none of its own; the chat's column and Settings >
    /// Usage do.
    func planAlert(dashboardID: UUID?, profile: String, provider: String) -> PlanAlertShown? {
        let quotas = planLimits[PlanLimitsOwner(dashboardID: dashboardID, profile: profile)]?.quotas ?? []
        return Self.planAlert(ProviderQuota.planLimits(quotas, provider: provider).inUse)
    }

    private static func planAlert(_ inUse: ProviderQuota?) -> PlanAlertShown? {
        guard let inUse, let summary = inUse.summary, let alert = summary.alert else { return nil }
        return PlanAlertShown(alert: alert, text: "\(inUse.title): \(ProviderQuotaLine.text(summary))")
    }

    /// Reads the chat on screen's quota unless it was asked for within
    /// `maxAge`: on its own dashboard's runtime for a chat opened in place
    /// from another combined dashboard, so its Hermes' quota shows there.
    /// The kept answer stands in at once; a failed read leaves what was
    /// shown. Settings > Usage's own reads land here too (loadProviderQuotas).
    ///
    /// `afterChatOnScreen`: the ring's read goes once the chat on screen is
    /// read back. Hermes answers one socket's requests one at a time, and
    /// `model.options` asks every provider for its quota (a second on Eric's
    /// host, 2026-12-17): sent as a return reconnected, the chat's resume
    /// waited behind it. The kept dot stands in meanwhile.
    func refreshPlanLimits(maxAge: TimeInterval, afterChatOnScreen: Bool = false) async {
        if afterChatOnScreen {
            // The kept dot shows while it waits (a fresh launch has none in
            // memory yet), for a chat opened in place from another combined
            // dashboard too: its own dashboard's kept answer, never counted
            // as asked, so the read still goes.
            // So do the reasoning levels its models take.
            let owner = planLimitsOwnerOnScreen
            if planLimits[owner] == nil || narrowedReasoning[owner] == nil, let dashboardID = owner.dashboardID,
               let kept = offlineChatCache.keptAnswer(KeptRoute.providerQuotas, dashboardID: dashboardID, profile: owner.profile) {
                if planLimits[owner] == nil {
                    planLimits[owner] = PlanLimitsRead(quotas: ProviderQuota.list(from: kept), askedAt: .distantPast)
                }
                if narrowedReasoning[owner] == nil { noteReasoningLevels(in: kept, for: owner) }
            }
            await waitForChatOnScreenToSettle()
            guard !Task.isCancelled else { return }
        }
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
        let owner = planLimitsOwnerInScope
        let current = planLimits[owner]
        if let current, Date().timeIntervalSince(current.askedAt) < maxAge { return }
        // Asked for now, so the ring and the sheet opening together ask once.
        planLimits[owner] = PlanLimitsRead(quotas: current?.quotas ?? keptProviderQuotas(), askedAt: Date())
        _ = await loadProviderQuotas()
    }

    /// An answer `loadProviderQuotas` read, kept for the dashboard and
    /// profile it was read for when they're still in scope (a read that
    /// lands after a switch is dropped); it never replaces another's, so a
    /// Settings > Usage read on screen leaves a far chat's ring as it was.
    func notePlanLimitsAnswer(_ quotas: [ProviderQuota], dashboardID: UUID?, profile: String) {
        let owner = PlanLimitsOwner(dashboardID: dashboardID, profile: profile)
        guard owner == planLimitsOwnerInScope else { return }
        planLimits[owner] = PlanLimitsRead(quotas: quotas, askedAt: Date())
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
