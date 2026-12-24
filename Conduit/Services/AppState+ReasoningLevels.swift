//
//  AppState+ReasoningLevels.swift
//  Conduit
//
//  The reasoning levels the composer's menu offers: the ones the chat's
//  model takes, as the Model sheet and every Model page read them off the
//  catalog they show (`ProviderInfo.reasoningLevels`). The composer shows no
//  catalog, so what narrows them is kept from every `model.options` answer
//  Conduit reads: the context ring's as a chat opens (AppState+PlanLimits),
//  the pickers' and Settings > Usage's. A Bot Chat runs in its bot's
//  profile, whose models can declare other levels, so its bot's are read.
//

import Foundation

extension AppState {
    /// Notes which models take fewer levels, from an answer read for that
    /// dashboard and profile. Published only when it says something new.
    /// `turn` is when the read was asked (`nextKeptAnswerTurn`): one that
    /// lands after a newer one says nothing; a kept answer has none.
    func noteReasoningLevels(in answer: [String: Any], for owner: PlanLimitsOwner, turn: Int = 0) {
        guard turn >= reasoningLevelsTurns[owner, default: 0] else { return }
        reasoningLevelsTurns[owner] = turn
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

    /// Whether any model read takes fewer: until one does, whose chat it is
    /// needn't be looked up.
    var narrowsReasoning: Bool { narrowedReasoning.values.contains { !$0.isEmpty } }

    /// The chat on screen's, a far chat's from its own dashboard.
    /// ComposerInputs reads it, so an answer landing redraws the menu.
    var reasoningLevelsOnScreen: [ReasoningEffortLevel] {
        guard narrowsReasoning else { return ReasoningEffortLevel.allCases }
        let owner = reasoningLevelsOwnerOnScreen
        let route = modelRouteOnScreen
        return reasoningLevels(dashboardID: owner.dashboardID, profile: owner.profile, provider: route.provider, model: route.model)
    }

    /// The model the composer's chip names: a new chat's pick until its
    /// runtime says, else what the chat on screen runs.
    var modelRouteOnScreen: (provider: String, model: String) {
        if let choice = composerModelChoice { return (choice.provider, choice.model) }
        return (chatRuntimeState.provider, chatRuntimeState.model)
    }

    /// The profile the chat on screen's turns run in, whatever profile is in
    /// use: the one its session was opened for (a voice job's), or its bot's
    /// for a Bot Chat.
    var chatOnScreenRunsIn: String {
        let opened: String? = onChatRuntimeValue(unreachable: nil) { activeSessionId.flatMap { client?.sessionProfile(for: $0) } }
        return opened ?? activeChatStoreProfile
    }

    private var reasoningLevelsOwnerOnScreen: PlanLimitsOwner {
        PlanLimitsOwner(dashboardID: planLimitsOwnerOnScreen.dashboardID, profile: chatOnScreenRunsIn)
    }

    /// Reads the levels its models take for a chat that runs in another
    /// profile than the one in use (a Bot Chat), which the ring's read
    /// (the profile in use's) doesn't say: once, over the dashboard's route,
    /// so the chat's socket isn't held. The Model sheet's read, the chat's
    /// own, brings them up to date.
    func readReasoningLevelsWhereChatRuns() async {
        let owner = reasoningLevelsOwnerOnScreen
        guard !profilesMatch(owner.profile, planLimitsOwnerOnScreen.profile), narrowedReasoning[owner] == nil else { return }
        switch chatRuntimeRoute {
        case .inScope:
            guard isConnected else { return }
            _ = await loadModelProviders(inProfile: owner.profile)
        case .far(let runtime):
            await actAcrossAwaits(onRuntime: runtime) { _ = await loadModelProviders(inProfile: owner.profile) }
        case .unreachable:
            return
        }
    }
}
