//
//  AppState+ProjectOrder.swift
//  Conduit
//
//  The Projects list's order (ProjectOrder): Recent, Name or Custom, kept
//  per dashboard and synced as `projects.order`, since Hermes keeps no
//  order for projects.
//

import Foundation

extension AppState {
    /// The Projects list's order for Sync across devices.
    var projectOrderSlot: SyncedPreferenceSlot {
        SyncedPreferenceSlot(
            key: ProjectOrder.syncKey,
            read: { [weak self] in self?.projectOrder.value },
            write: { [weak self] value in
                self?.setProjectOrder(ProjectOrder(value: value))
            },
            merge: .appendHostNames
        )
    }

    /// Saves the Projects list's order, set here or from Sync across devices.
    func setProjectOrder(_ order: ProjectOrder) {
        guard order != projectOrder else { return }
        projectOrder = order
        order.save(to: defaults, scope: dashboardListsScope)
    }

    /// `projects` as the Projects lists show them: Home, then the order picked.
    func arrangedProjects(_ projects: [ProjectSummary]) -> [ProjectSummary] {
        projectOrder.arranged(projects, hiding: activeGuestPrivateSessions)
    }

    /// Recent, Name or Custom, from the Projects heading's sort button.
    func setProjectSort(_ sort: ProjectSort) {
        var order = projectOrder
        order.sort = sort
        setProjectOrder(order)
    }

    /// Move Earlier (-1) or Later (1) among the projects `shown`; picks Custom.
    func moveProject(_ project: ProjectSummary, by step: Int, shown: [ProjectSummary]) {
        setProjectOrder(projectOrder.moving(project, by: step, shown: shown))
    }

    /// A project dragged in place among the projects `shown`; picks Custom.
    func moveProjects(fromOffsets source: IndexSet, toOffset destination: Int, shown: [ProjectSummary]) {
        setProjectOrder(projectOrder.moving(fromOffsets: source, toOffset: destination, shown: shown))
    }
}
