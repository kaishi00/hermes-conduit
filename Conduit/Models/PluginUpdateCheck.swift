//
//  PluginUpdateCheck.swift
//  Conduit
//
//  Hermes' answer to "which plugins have an update?" (`plugins.manage`
//  `check`), a read-only ask that fetches from every plugin's source.
//

import Foundation

/// One plugin with an update Conduit can run.
struct PluginUpdateItem: Identifiable, Equatable {
    /// Its folder: what Hermes checks and updates a plugin by.
    let id: String
    let name: String
    let plugin: AgentPluginRow
}

/// What the check found: the plugins with an update, and the ones Hermes
/// couldn't check, with its reason.
struct PluginUpdateCheck: Equatable {
    struct Problem: Identifiable, Equatable {
        let id: String
        let name: String
        let reason: String
    }

    var updates: [PluginUpdateItem] = []
    var problems: [Problem] = []

    /// JSON-RPC's unknown method, and `plugins.manage`'s unknown action
    /// (`_run_action`): a Hermes that predates the check.
    static let unsupportedCodes: Set<Int> = [HermesClient.methodNotFoundCode, 4017]

    /// Nil for an answer with no check in it. A row is named by its folder,
    /// while Hermes lists the plugin under its manifest's name.
    init?(_ answer: [String: Any]) {
        guard let rows = answer["check_results"] as? [Any] else { return nil }
        let installed = PluginProfileRecords(answer)?.rows ?? []
        for case let row as [String: Any] in rows {
            guard let folder = row["name"] as? String, !folder.isEmpty else { continue }
            let plugin = installed.first { $0.path != nil && $0.folderName == folder } ?? AgentPluginRow(
                name: folder, version: nil, description: "", source: "user", runtimeStatus: "inactive",
                canRemove: true, canUpdateGit: false, path: nil, authRequired: false, authCommand: nil
            )
            // The Conduit plugin keeps its own page, check and restart.
            guard !plugin.isConduitPlugin else { continue }
            let needsFixing = Self.firstLine(row["needs_fixing"])
            let available = row["update_available"] as? Bool
            if available == true, needsFixing == nil {
                updates.append(PluginUpdateItem(id: folder, name: plugin.name, plugin: plugin))
                continue
            }
            // One made or cloned by hand has no source to ask: nothing failed.
            let kind = row["class"] as? String ?? ""
            guard needsFixing != nil || (available == nil && kind != "manual" && kind != "self-cloned") else { continue }
            problems.append(Problem(
                id: folder, name: plugin.name,
                reason: needsFixing ?? Self.firstLine(row["reason"]) ?? AppLocalization.string("Unknown")
            ))
        }
    }

    /// Git's errors run over several lines; the first says what happened.
    private static func firstLine(_ value: Any?) -> String? {
        (value as? String)?
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }
}

enum PluginUpdateCheckState: Equatable {
    case checking
    case found(PluginUpdateCheck)
    case failed(String)
}

/// How one plugin's update from Check for Updates went. Each keeps its own,
/// so one that fails or asks for more hides nothing about the others.
enum PluginUpdateRun: Equatable {
    case running
    case updated
    case upToDate
    /// The new version adds these; nothing changed until they're accepted.
    case needsApproval([String])
    case failed(String)

    /// Whether Update Selected can run it (again).
    var canRun: Bool {
        if case .failed = self { return true }
        return false
    }
}
