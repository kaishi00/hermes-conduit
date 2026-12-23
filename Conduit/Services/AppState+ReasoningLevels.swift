//
//  AppState+ReasoningLevels.swift
//  Conduit
//
//  The reasoning levels the composer's menu offers: the ones the chat's
//  model takes, as the Model sheet and every Model page read them off the
//  catalog they show (`ProviderInfo.reasoningLevels`). The composer shows no
//  catalog, so what narrows them is kept from every `model.options` answer
//  Conduit reads: the context ring's as a chat opens (AppState+PlanLimits),
//  the pickers' and Settings > Usage's.
//

import Foundation

extension AppState {
    /// Notes which models take fewer levels, from an answer read for that
    /// dashboard and profile. Published only when it says something new.
    func noteReasoningLevels(in answer: [String: Any], for owner: PlanLimitsOwner) {
        let rows = ProviderInfo.narrowingReasoning(in: answer)
        guard narrowedReasoning[owner] != rows else { return }
        narrowedReasoning[owner] = rows
    }

    /// The levels a chat's model takes there, as last read: all of them
    /// where Hermes names none, or hasn't answered yet.
    func reasoningLevels(dashboardID: UUID?, profile: String, provider: String, model: String) -> [ReasoningEffortLevel] {
        let rows = narrowedReasoning[PlanLimitsOwner(dashboardID: dashboardID, profile: profile)] ?? []
        return rows.row(named: provider)?.reasoningLevels(for: model) ?? ReasoningEffortLevel.allCases
    }

    /// The chat on screen's, a far chat's from its own dashboard.
    /// ComposerInputs reads it, so an answer landing redraws the menu.
    var reasoningLevelsOnScreen: [ReasoningEffortLevel] {
        let owner = planLimitsOwnerOnScreen
        return reasoningLevels(
            dashboardID: owner.dashboardID,
            profile: owner.profile,
            provider: chatRuntimeState.provider,
            model: chatRuntimeState.model
        )
    }
}
