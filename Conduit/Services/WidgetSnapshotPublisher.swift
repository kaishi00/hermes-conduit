import Foundation

/// Coalesces bursts of widget snapshot writes into a single `WidgetCenter`
/// timeline reload after `delay` seconds, accumulating whether any write in
/// the window changed `WidgetBots` so the Bots widget is only reloaded when
/// its roster or language actually changed.
@MainActor
final class WidgetReloadDebouncer {
    static let defaultDelay: TimeInterval = 3

    private let delay: TimeInterval
    private let onReload: (_ botsChanged: Bool) -> Void
    private var pendingBotsChanged = false
    private var task: Task<Void, Never>?

    init(delay: TimeInterval = defaultDelay, onReload: @escaping (_ botsChanged: Bool) -> Void) {
        self.delay = delay
        self.onReload = onReload
    }

    deinit {
        task?.cancel()
    }

    var isPending: Bool { task != nil }

    func schedule(botsChanged: Bool) {
        pendingBotsChanged = pendingBotsChanged || botsChanged
        guard task == nil else { return }
        let wait = delay
        task = Task { [weak self] in
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
            }
            guard !Task.isCancelled, let self else { return }
            self.fireNow()
        }
    }

    func flushNow() {
        guard task != nil else { return }
        task?.cancel()
        fireNow()
    }

    func cancel() {
        task?.cancel()
        task = nil
        pendingBotsChanged = false
    }

    private func fireNow() {
        task = nil
        let reloadBots = pendingBotsChanged
        pendingBotsChanged = false
        onReload(reloadBots)
    }
}

@MainActor
struct WidgetSnapshotPublisher {
    private let store: WidgetSnapshotStore
    private let reload: (_ botsChanged: Bool) -> Void

    init(store: WidgetSnapshotStore, reload: @escaping () -> Void) {
        self.store = store
        self.reload = { _ in reload() }
    }

    init(store: WidgetSnapshotStore, reloadWithBots reload: @escaping (_ botsChanged: Bool) -> Void) {
        self.store = store
        self.reload = reload
    }

    func publish(_ workspace: WidgetWorkspaceSnapshot, current: WidgetWorkspaceID?, language: String) throws {
        let previous = store.read()
        var workspaces = Dictionary(uniqueKeysWithValues: (previous?.workspaces ?? []).map { ($0.id, $0) })
        workspaces[workspace.id] = workspace
        let snapshot = WidgetSnapshot(
            appLanguage: language,
            currentWorkspaceID: current,
            workspaces: Array(workspaces.values)
        )
        try writeIfChanged(snapshot, previous: previous)
    }

    /// Workspaces of dashboards not on screen (the other combined ones),
    /// written together; the current workspace stays as it is. `over`: the
    /// snapshot as the caller just read it.
    func publish(others: [WidgetWorkspaceSnapshot], over previous: WidgetSnapshot?, language: String) throws {
        var workspaces = Dictionary((previous?.workspaces ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for workspace in others { workspaces[workspace.id] = workspace }
        try writeIfChanged(WidgetSnapshot(
            appLanguage: language,
            currentWorkspaceID: previous?.currentWorkspaceID,
            workspaces: Array(workspaces.values)
        ), previous: previous)
    }

    func remove(dashboardID: UUID) throws {
        guard let previous = store.read() else { return }
        let workspaces = previous.workspaces.filter { $0.id.dashboardID != dashboardID }
        let current = previous.currentWorkspaceID?.dashboardID == dashboardID ? nil : previous.currentWorkspaceID
        try writeIfChanged(WidgetSnapshot(appLanguage: previous.appLanguage, currentWorkspaceID: current, workspaces: workspaces), previous: previous)
    }

    func retainProfiles(_ profiles: Set<String>, dashboardID: UUID) throws {
        guard let previous = store.read() else { return }
        let workspaces = previous.workspaces.filter {
            $0.id.dashboardID != dashboardID || profiles.contains($0.id.profile)
        }
        let current = previous.currentWorkspaceID.flatMap { id in
            id.dashboardID != dashboardID || profiles.contains(id.profile) ? id : nil
        }
        try writeIfChanged(WidgetSnapshot(appLanguage: previous.appLanguage, currentWorkspaceID: current, workspaces: workspaces), previous: previous)
    }

    /// A dashboard renamed (Dashboard names): every workspace of it the
    /// widgets and Siri keep says its new name.
    func relabel(dashboardID: UUID, label: String) throws {
        guard let previous = store.read() else { return }
        let workspaces = previous.workspaces.map { workspace in
            guard workspace.id.dashboardID == dashboardID, workspace.dashboardLabel != label else { return workspace }
            return WidgetWorkspaceSnapshot(
                id: workspace.id, dashboardLabel: label, profileLabel: workspace.profileLabel,
                lastConversation: workspace.lastConversation, choices: workspace.choices, recency: workspace.recency
            )
        }
        try writeIfChanged(WidgetSnapshot(appLanguage: previous.appLanguage, currentWorkspaceID: previous.currentWorkspaceID, workspaces: workspaces), previous: previous)
    }

    func updateLanguage(_ language: String) throws {
        guard let previous = store.read() else { return }
        try writeIfChanged(WidgetSnapshot(appLanguage: language, currentWorkspaceID: previous.currentWorkspaceID, workspaces: previous.workspaces), previous: previous)
    }

    func updateCurrentWorkspace(_ current: WidgetWorkspaceID?, language: String) throws {
        let previous = store.read()
        let selected = current.flatMap { $0.isValid ? $0 : nil }
        try writeIfChanged(WidgetSnapshot(
            appLanguage: language,
            currentWorkspaceID: selected,
            workspaces: previous?.workspaces ?? []
        ), previous: previous)
    }

    private func writeIfChanged(_ snapshot: WidgetSnapshot, previous: WidgetSnapshot?) throws {
        // The store compares the deterministic encoding with the bytes on
        // disk (WidgetConversationReference equality deliberately ignores
        // botLabel), so an unchanged snapshot is neither written nor reloaded.
        guard try store.write(snapshot) else { return }
        let botsChanged = previous == nil
            || previous?.appLanguage != snapshot.appLanguage
            || WidgetBots.bots(in: previous) != WidgetBots.bots(in: snapshot)
        reload(botsChanged)
    }
}
