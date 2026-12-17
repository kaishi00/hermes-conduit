//
//  AppState+CombinedTasks.swift
//  Conduit
//
//  The Tasks tab showing another combined dashboard's profile in place: a
//  tap on its face on Tasks' strip shows its Board and its scheduled jobs,
//  read and acted on through that dashboard's kept connection, with no
//  switch (as Pulse's chips show another dashboard's feed, and as the
//  desktop's Tasks reads every combined Hermes, desktop#342).
//

import Combine
import Foundation

/// Another dashboard's profile a surface shows in place with a bot state of
/// its own: its scheduled jobs, their runs and notification choices, kept
/// apart from the screen's (`AppState.screenBot`), so nothing read there
/// lands on the bot on screen. While work runs in it
/// (`AppState.readingTasksRuntime`, `actingOnTasksRuntime`), AppState's
/// forwarders read this bot and this profile on that dashboard's runtime.
@MainActor
final class FarBotScope {
    let focus: ChatsFarProfileFocus
    private(set) weak var runtime: DashboardRuntime?
    let bot = BotState()

    init(focus: ChatsFarProfileFocus, runtime: DashboardRuntime) {
        self.focus = focus
        self.runtime = runtime
    }
}

extension AppState {
    /// The far bot work runs in, while its runtime is the one acted on.
    var farBotScope: FarBotScope? {
        guard let scope = RuntimeScope.bot, let runtime = scope.runtime, runtime === shownRuntime else { return nil }
        return scope
    }

    /// The far profile Tasks shows, while it still can: that dashboard not
    /// the one on screen, still kept on the same runtime, and its Hermes
    /// still listing the profile. Otherwise none,
    /// and Tasks shows the one on screen's.
    var tasksScope: FarBotScope? {
        guard let focus = tasksFarProfile, focus.dashboardID != dashboardIDOnScreen,
              let runtime = keptDashboardRuntimes[focus.dashboardID]?.runtime,
              let scope = farTasksScope, scope.focus == focus, scope.runtime === runtime,
              // One its Hermes no longer lists has left the strip.
              farProfileStillListed(focus) else { return nil }
        return scope
    }

    var tasksFarProfileInEffect: ChatsFarProfileFocus? { tasksScope?.focus }

    /// The dashboard Tasks shows: a far profile's, else the one on screen.
    var tasksDashboardID: UUID? { tasksScope?.focus.dashboardID ?? activeDashboardID }

    /// A tap on another combined dashboard's face on Tasks' strip: its
    /// Board and its profile's scheduled jobs shown in place through its
    /// kept connection, no switch. False when it isn't kept connected: the
    /// tap switches there as before.
    @discardableResult
    func focusTasksOnFarProfile(_ profile: String, in dashboardID: UUID) -> Bool {
        guard dashboardID != dashboardIDOnScreen,
              let runtime = runtime(for: dashboardID), runtime.isConnected else { return false }
        let focus = ChatsFarProfileFocus(dashboardID: dashboardID, profile: profile)
        if farTasksScope?.focus != focus || farTasksScope?.runtime !== runtime {
            let scope = FarBotScope(focus: focus, runtime: runtime)
            farTasksScope = scope
            // Its jobs and its runtime publish as AppState's while Tasks shows them.
            farTasksBotChanges = scope.bot.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            republishRuntime(runtime, for: "tasks")
        }
        if tasksFarProfile != focus { tasksFarProfile = focus }
        // Its jobs' buttons follow what its own plugin serves (notification
        // switches, Bot Chat reports), read once when not known yet.
        Task { @MainActor [weak self] in await self?.readKeptPluginStatusIfUnknown(dashboardID) }
        return true
    }

    func clearTasksFarProfile() {
        if tasksFarProfile != nil { tasksFarProfile = nil }
        farTasksScope = nil
        farTasksBotChanges = nil
        republishRuntime(nil, for: "tasks")
    }

    /// What Tasks draws, from the far profile it shows, if any: AppState's
    /// forwarders read that dashboard's runtime, its bot and its profile.
    func readingTasksRuntime<T>(_ body: () -> T) -> T {
        guard let scope = tasksScope, let runtime = scope.runtime else { return body() }
        return act(onRuntime: runtime) { RuntimeScope.$bot.withValue(scope) { body() } }
    }

    /// What Tasks does (a read, Run now, a save), on the far profile it
    /// shows, if any, across awaits: a Task made inside carries it on.
    func actingOnTasksRuntime<T>(_ body: () async -> T) async -> T {
        guard let scope = tasksScope, let runtime = scope.runtime else { return await body() }
        return await actAcrossAwaits(onRuntime: runtime) {
            await RuntimeScope.$bot.withValue(scope) { await body() }
        }
    }

    /// `readingTasksRuntime` where `reads` (a sheet Tasks opened,
    /// `readsFarTasks`); the one on screen's elsewhere.
    func readingTasksRuntime<T>(if reads: Bool, _ body: () -> T) -> T {
        reads ? readingTasksRuntime(body) : body()
    }

    /// `actingOnTasksRuntime` where `reads`.
    func actingOnTasksRuntime<T>(if reads: Bool, _ body: () async -> T) async -> T {
        reads ? await actingOnTasksRuntime(body) : await body()
    }

    /// `actingOnTasksRuntime` where `reads`, in a Task of its own.
    func onTasksRuntime(if reads: Bool, _ body: @escaping @MainActor () async -> Void) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if reads { await self.actingOnTasksRuntime(body) } else { await body() }
        }
    }

    /// Throwing, for a save.
    func actingOnTasksRuntimeThrowing<T>(_ body: () async throws -> T) async throws -> T {
        guard let scope = tasksScope, let runtime = scope.runtime else { return try await body() }
        return try await actAcrossAwaits(onRuntime: runtime) {
            try await RuntimeScope.$bot.withValue(scope) { try await body() }
        }
    }

    /// A scheduled run's chat from Tasks: a far profile's opens in place on
    /// its own dashboard (`openFarWorkstreamInPlace`), the one on screen's
    /// as before. One that can't open there says so.
    func openScheduledRunChat(_ sessionID: String) {
        if let focus = tasksFarProfileInEffect {
            openFarWorkstreamInPlace(sessionID, profile: focus.profile, in: focus.dashboardID)
            return
        }
        requestOpenSession(sessionID)
    }
}
