//
//  AppState+Workspace.swift
//  Conduit
//
//  The Folder tab in Artifacts (#1389): which folders it can open, the
//  client for the plugin's workspace routes, a file path tapped in a reply,
//  and the nudge to refresh when Hermes changes files.
//

import Foundation

extension AppState {
    /// Whether the host's notifier plugin serves the Folder tab's search,
    /// recent files and file actions. Without it the tab still browses and
    /// opens files, through Hermes' own routes.
    var supportsWorkspaceFiles: Bool {
        notifierPlugin.reports(WorkspaceFilesClient.capability)
    }

    /// The profile whose files the open chat works in: a Bot Chat's bot,
    /// else the profile in use.
    var workspaceProfile: String {
        guard let sessionID = activeSessionId, !sessionID.isEmpty else { return activeProfile }
        let ids = activeChatArtifactSessionIDs
        return botStoreProfile(forSessionIDs: ids.isEmpty ? [sessionID] : ids) ?? activeProfile
    }

    // MARK: - Another combined dashboard's chat

    /// The dashboard a Folder tab for `far`'s chat reads, when it isn't the
    /// one on screen: another combined dashboard's, whose chat is open in
    /// place. Nil for the dashboard on screen's chat.
    func workspaceFarDashboardID(_ far: FarChatOwner?) -> UUID? {
        guard let id = far?.dashboardID, id != dashboardIDOnScreen else { return nil }
        return id
    }

    /// The bridge a Folder tab's request goes through: the dashboard's in
    /// scope, or a far chat's own dashboard's kept one (nil once that
    /// dropped), whichever dashboard is in scope when it's asked.
    func workspaceBridge(farDashboard id: UUID?) -> DashboardTicketBridge? {
        guard let id else { return dashboardTicketBridge }
        guard id != dashboardIDOnScreen else { return runtimeOnScreen.dashboardTicketBridge }
        return keptDashboardRuntimes[id]?.bridge
    }

    /// The plugin a Folder tab asks: a far chat's own dashboard's.
    func workspacePlugin(_ far: FarChatOwner?) -> NotifierPluginStatus {
        guard let id = workspaceFarDashboardID(far) else { return notifierPlugin }
        return runtime(for: id)?.notifierPlugin ?? NotifierPluginStatus()
    }

    /// `supportsWorkspaceFiles` for a far chat's own dashboard.
    func supportsWorkspaceFiles(far: FarChatOwner?) -> Bool {
        workspacePlugin(far).reports(WorkspaceFilesClient.capability)
    }

    /// Whether a Folder tab's host can be reached: a far chat's own
    /// dashboard's kept connection.
    func workspaceIsConnected(_ far: FarChatOwner?) -> Bool {
        guard let id = workspaceFarDashboardID(far) else { return isConnected }
        return runtime(for: id)?.isConnected ?? false
    }

    /// `workspaceProfile` for a far chat: the profile its files are in on
    /// its own dashboard (its Bot Chat's bot there), read in that
    /// dashboard's scope; its profile there while that isn't connected.
    func workspaceProfile(far: FarChatOwner?) -> String {
        guard let far, let id = workspaceFarDashboardID(far) else { return workspaceProfile }
        guard let runtime = runtime(for: id) else { return far.profile }
        return act(onRuntime: runtime) { workspaceProfile }
    }

    /// Whose Folder tab answers stand: the dashboard on screen's visit, or a
    /// far chat's own dashboard's kept connection while it's kept.
    func workspaceRuntimeOwner(_ far: FarChatOwner?) -> DashboardRuntimeOwner? {
        guard let id = workspaceFarDashboardID(far) else { return currentDashboardRuntimeOwner() }
        return workspaceBridge(farDashboard: id).map {
            DashboardRuntimeOwner(dashboardID: id, bridge: $0, switchGeneration: dashboardSwitchGeneration)
        }
    }

    /// Whether an answer asked under `owner` still belongs to its Folder
    /// tab: the dashboard on screen's visit, or that dashboard's kept
    /// connection, still kept and not come on screen since.
    func ownsWorkspaceRuntime(_ owner: DashboardRuntimeOwner) -> Bool {
        guard let id = owner.dashboardID, id != dashboardIDOnScreen else { return ownsDashboardRuntime(owner) }
        // A switch ends every answer asked before it: one asked on the
        // dashboard switched away from, whose bridge stays kept, too.
        return owner.switchGeneration == dashboardSwitchGeneration && keptDashboardRuntimes[id]?.bridge === owner.bridge
    }

    /// Where a Folder tab's listings are kept: on the dashboard on screen.
    /// A far chat's folder isn't kept here, as its Artifacts aren't.
    func workspaceAnswers(profile: String, far: FarChatOwner?) -> KeptAnswers {
        guard workspaceFarDashboardID(far) != nil else { return screenAnswers(profile: profile) }
        return KeptAnswers(kept: { _ in nil }, keep: { _, _, read in try await read() })
    }

    func workspaceFilesClient(profile: String, far: FarChatOwner? = nil) -> WorkspaceFilesClient {
        // A far chat's requests go through its own dashboard's kept
        // connection, whatever is in scope when they're asked.
        let farID = workspaceFarDashboardID(far)
        // An encoded body goes only to the dashboard the client was made on:
        // one switched to while it was encoded isn't sent the file.
        let startedOn = workspaceBridge(farDashboard: farID)
        return WorkspaceFilesClient(profile: profile, request: { [weak self] path, method, body in
            guard let bridge = self?.workspaceBridge(farDashboard: farID) else { throw DashboardTicketBridgeError.notReady }
            // A search walks the whole folder.
            return try await bridge.requestJSON(path: path, method: method, body: body, timeoutMilliseconds: 45_000)
        }, sendEncoded: { [weak self] path, body in
            guard let bridge = startedOn, self?.workspaceBridge(farDashboard: farID) === bridge else {
                throw DashboardTicketBridgeError.notReady
            }
            // An upload carries the file (up to 25 MB): longer for a bigger
            // one, as a room's files get.
            return try await bridge.requestEncodedJSON(
                path: path,
                encodedBody: body,
                timeoutMilliseconds: max(45_000, body.count / 64)
            )
        })
    }

    /// The open chat's working folder, when Hermes has reported one.
    var chatWorkspaceFolder: String? {
        let cwd = runtime.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        return cwd.isEmpty ? nil : cwd
    }

    /// `chatWorkspaceFolder` for a far chat: as its own dashboard's runtime
    /// has it.
    func chatWorkspaceFolder(far: FarChatOwner?) -> String? {
        guard let id = workspaceFarDashboardID(far) else { return chatWorkspaceFolder }
        let cwd = runtime(for: id)?.runtime.cwd.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return cwd.isEmpty ? nil : cwd
    }

    /// The folders the Folder tab can open: the chat's own (with `chat`),
    /// then each project's, then the ones opened with Open Folder…, once each.
    /// A far chat's are its own dashboard's: its folder and the ones opened
    /// for it there, with no projects, which are the bot on screen's.
    func workspaceRoots(includingChat chat: Bool, far: FarChatOwner? = nil) -> [WorkspaceRoot] {
        var roots: [WorkspaceRoot] = []
        var seen = Set<String>()
        let farID = workspaceFarDashboardID(far)
        if chat, let folder = chatWorkspaceFolder(far: far) {
            roots.append(WorkspaceRoot(path: folder, title: AppLocalization.string("This chat's folder", table: .chat), kind: .chat))
            seen.insert(Self.normalizedWorkspacePath(folder))
        }
        for project in farID == nil ? projects : [] {
            guard let path = project.primaryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty,
                  seen.insert(Self.normalizedWorkspacePath(path)).inserted else { continue }
            roots.append(WorkspaceRoot(path: path, title: project.title, kind: .project))
        }
        for path in openedWorkspaceFolders(profile: workspaceProfile(far: far), far: far)
        where seen.insert(Self.normalizedWorkspacePath(path)).inserted {
            // A Windows host's paths use backslashes; a POSIX name may hold one.
            let name = Self.workspaceName(path)
            roots.append(WorkspaceRoot(path: path, title: name.isEmpty ? path : name, kind: .opened))
        }
        return roots
    }

    nonisolated static func normalizedWorkspacePath(_ path: String) -> String {
        // A POSIX name may end in a backslash: only slashes are trimmed there.
        let posix = path.hasPrefix("/") || path.hasPrefix("~")
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") || (!posix && trimmed.hasSuffix("\\")) { trimmed.removeLast() }
        return trimmed
    }

    /// Whether `path` is `folder` or inside it. A Windows host's paths
    /// may use backslashes; a POSIX path only slashes.
    static func workspacePath(_ path: String, isIn folder: String) -> Bool {
        let base = normalizedWorkspacePath(folder)
        if path == base { return true }
        let posix = base.hasPrefix("/") || base.hasPrefix("~")
        return (posix ? ["/"] : ["/", "\\"]).contains { separator in
            path.hasPrefix(base.hasSuffix(separator) ? base : base + separator)
        }
    }

    /// `path`'s last part, split as `workspacePath(_:isIn:)` splits.
    nonisolated static func workspaceName(_ path: String) -> String {
        // A POSIX name may end in a backslash: only slashes are trimmed there.
        let posix = path.hasPrefix("/") || path.hasPrefix("~")
        var normalized = path
        while normalized.count > 1, normalized.hasSuffix("/") || (!posix && normalized.hasSuffix("\\")) {
            normalized.removeLast()
        }
        guard let cut = normalized.lastIndex(where: { $0 == "/" || (!posix && $0 == "\\") }) else { return normalized }
        return String(normalized[normalized.index(after: cut)...])
    }

    /// The folder holding `path`, or nil at the top of the disk: what the
    /// project folder picker's Enclosing Folder opens (issue 1661). Hermes
    /// gives a Windows host's paths with backslashes.
    nonisolated static func parentWorkspacePath(_ path: String) -> String? {
        let normalized = normalizedWorkspacePath(path.trimmingCharacters(in: .whitespacesAndNewlines))
        let posix = normalized.hasPrefix("/") || normalized.hasPrefix("~")
        guard !normalized.isEmpty, normalized != "/", normalized != "~",
              normalized.range(of: #"^[A-Za-z]:[\\/]?$"#, options: .regularExpression) == nil,
              // A POSIX path's name may hold a backslash: only a slash
              // separates there.
              let cut = normalized.lastIndex(where: { $0 == "/" || (!posix && $0 == "\\") }) else { return nil }
        let parent = String(normalized[..<cut])
        if parent.isEmpty { return "/" }
        if parent.range(of: #"^[A-Za-z]:$"#, options: .regularExpression) != nil {
            return parent + String(normalized[cut])
        }
        return parent
    }

    /// A path a reply named, made absolute: a relative one is in the open
    /// chat's working folder, as Hermes wrote it there.
    /// A far chat's is in its folder on its own dashboard.
    func absoluteWorkspacePath(_ path: String, far: FarChatOwner? = nil) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isAbsoluteWorkspacePath(trimmed) { return trimmed }
        guard let folder = chatWorkspaceFolder(far: far) else { return trimmed }
        var relative = trimmed
        while relative.hasPrefix("./") { relative.removeFirst(2) }
        // A POSIX folder's name may end in a backslash: only a slash ends it.
        let posix = folder.hasPrefix("/") || folder.hasPrefix("~")
        let separator = folder.hasSuffix("/") || (!posix && folder.hasSuffix("\\")) ? "" : "/"
        return folder + separator + relative
    }

    /// Where a file sent in the open chat may be on the host, likeliest
    /// first. Hermes names it in the message from the chat's working folder
    /// when its attachments folder is inside that ("`.hermes/attachments/…`"
    /// for a chat in the home folder, the default), and by its full path
    /// otherwise (issue 5111). The plugin finds the first kind; without it,
    /// or if the chat has moved to another folder since, it is looked for in
    /// the chat's folder, then in the home folder.
    func hostPaths(ofSentFile path: String) async -> [String] {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Self.isAbsoluteWorkspacePath(trimmed) else { return [trimmed] }
        let far = farChat
        // Read before the wait: another chat may be open by its end.
        let joined = absoluteWorkspacePath(trimmed, far: far)
        let ids = activeChatArtifactSessionIDs
        if !ids.isEmpty, workspacePlugin(far).reports(WorkspaceFilesClient.resolveCapability),
           let found = try? await workspaceFilesClient(profile: workspaceProfile(far: far), far: far)
               .resolve(path: trimmed, sessionIDs: ids) {
            return [found]
        }
        return Self.sentFileCandidates(trimmed, inFolder: joined)
    }

    /// `joined` is `path` in the chat's folder, or `path` itself when the
    /// chat has none.
    nonisolated static func sentFileCandidates(_ path: String, inFolder joined: String) -> [String] {
        let home = path.hasPrefix(".hermes/") ? "~/" + path : nil
        return (joined == path ? [home ?? path] : [joined, home].compactMap { $0 })
    }

    /// Whether a sent file's reference names a file on the host to read,
    /// not a copy on this device. A bare name (`brief.pdf`) is a file in its
    /// chat's folder (issue 5366).
    nonisolated static func namesHostFile(_ uri: String) -> Bool {
        !uri.isEmpty && !uri.hasPrefix("data:") && !uri.contains("://")
    }

    /// A file path tapped in a reply: the open chat shows it in the Folder
    /// tab (beside the chat on a wide window, in its Artifacts sheet on a
    /// phone).
    ///
    /// A bare name or a relative path (`AppState.swift`) is often not in the
    /// chat's folder: the folder is unset, or the agent worked elsewhere. The
    /// plugin finds where the chat's own tool calls had it (issue 1809), and
    /// says so plainly when the host has no such file.
    ///
    /// A far chat's (another combined dashboard's, open in place) is looked
    /// up and shown on its own dashboard, through its kept connection.
    func revealWorkspaceFile(_ path: String, line: Int? = nil) {
        let far = farChat
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // A later tap wins over a lookup still running for an earlier one.
        workspaceRevealGeneration &+= 1
        let generation = workspaceRevealGeneration
        // Each id the open chat goes by; none in a group room, whose tap
        // opens the projects' folders as before.
        let ids = activeChatArtifactSessionIDs
        // A folder link (`src/app/`) is asked only of a plugin that finds
        // folders; an older one would say it isn't there (desktop issue 686).
        // A backslash ends a folder only on a Windows host (issue 2303).
        let windowsHost = chatWorkspaceFolder(far: far).map { !($0.hasPrefix("/") || $0.hasPrefix("~")) } ?? false
        let folderLink = trimmed.hasSuffix("/") || (windowsHost && trimmed.hasSuffix("\\"))
        guard !WorkspaceDocumentPolicy.isEnvironmentFile(trimmed), !Self.isAbsoluteWorkspacePath(trimmed), !ids.isEmpty,
              workspacePlugin(far).reports(WorkspaceFilesClient.resolveCapability),
              !folderLink || workspacePlugin(far).reports(WorkspaceFilesClient.resolveFoldersCapability),
              let owner = workspaceRuntimeOwner(far) else {
            clearWorkspaceLookupNotice()
            workspaceReveal = WorkspaceReveal(path: absoluteWorkspacePath(trimmed, far: far), line: line)
            return
        }
        let client = workspaceFilesClient(profile: workspaceProfile(far: far), far: far)
        let session = activeSessionId
        Task { @MainActor [weak self] in
            let answer: Result<String?, Error>
            do {
                answer = .success(try await client.resolve(path: trimmed, sessionIDs: ids))
            } catch {
                answer = .failure(error)
            }
            guard let self, self.workspaceRevealGeneration == generation, self.ownsWorkspaceRuntime(owner),
                  self.activeSessionId == session, self.farChat == far else { return }
            self.showWorkspaceLookup(answer, for: trimmed, line: line, far: far)
        }
    }

    /// What the plugin's lookup of a tapped name says: the file it found,
    /// that the host has none (said above the composer, which shows while
    /// the chat is open and connected), or, when the lookup itself failed,
    /// the chat's folder as before.
    func showWorkspaceLookup(_ answer: Result<String?, Error>, for path: String, line: Int?, far: FarChatOwner? = nil) {
        // An earlier tap's "isn't on the server" goes once a later one
        // answers; any other notice stays.
        clearWorkspaceLookupNotice()
        switch answer {
        case .success(let found?):
            workspaceReveal = WorkspaceReveal(path: found, line: line)
        case .success(nil):
            // A relative name splits as the chat's folder does: a POSIX
            // host's name may hold a backslash.
            let windowsHost = chatWorkspaceFolder(far: far).map { !($0.hasPrefix("/") || $0.hasPrefix("~")) } ?? false
            let name = Self.isAbsoluteWorkspacePath(path) || windowsHost
                ? Self.workspaceName(path)
                : Self.workspaceName("/" + path)
            let notice = AppLocalization.string("\(name) isn’t on the server. It may have been deleted, or it’s on another computer.", table: .chat)
            // A notice already up (a message that came back) waits under
            // this one and comes back when it goes.
            if let shown = composerNotice {
                workspaceNoticeUnder = (shown, composerNoticeSystemImage)
            }
            composerNotice = notice
            composerNoticeSystemImage = "questionmark.folder"
            workspaceLookupNotice = notice
        case .failure:
            workspaceReveal = WorkspaceReveal(path: absoluteWorkspacePath(path, far: far), line: line)
        }
    }

    /// Takes away the last file lookup's notice, if it's still the one shown.
    func clearWorkspaceLookupNotice() {
        if let said = workspaceLookupNotice, composerNotice == said {
            composerNotice = workspaceNoticeUnder?.text
            if let under = workspaceNoticeUnder { composerNoticeSystemImage = under.systemImage }
        }
        workspaceLookupNotice = nil
        workspaceNoticeUnder = nil
    }

    /// A path from the top of a disk or a home folder, as opposed to one
    /// inside a folder.
    static func isAbsoluteWorkspacePath(_ path: String) -> Bool {
        path.hasPrefix("/") || path.hasPrefix("~") || path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
    }

    /// Hermes finished a tool that may have changed files: an open Folder
    /// tab reads its folders again.
    func noteWorkspaceToolCompleted(_ name: String) {
        guard Self.workspaceChangingTools.contains(name.lowercased()) else { return }
        workspaceChanges &+= 1
    }

    /// Tools that write, move or delete files, or run commands that can.
    static let workspaceChangingTools: Set<String> = [
        "write_file", "patch", "edit_file", "apply_patch", "str_replace_editor", "create_file", "delete_file",
        "move_file", "terminal", "execute_code", "shell", "bash", "run_command", "image_generate",
        "text_to_speech", "browser_screenshot",
    ]

    /// Ask the same file authority as the preview for the resolved target.
    /// Older Hermes installations can echo it through their text route.
    static func resolvedWorkspaceFilePath(_ path: String, profile: String, bridge: DashboardTicketBridge,
                                          explicitProfile: Bool = false) async throws -> String? {
        guard let encoded = DashboardPath.encodedQueryComponent(path) else { return nil }
        func endpoint(_ action: String) -> String {
            let route = "/api/fs/\(action)?path=\(encoded)"
            return explicitProfile ? DashboardPath.withExplicitProfile(route, profile: profile)
                : DashboardPath.withProfile(route, profile: profile)
        }
        let result: [String: Any]
        do {
            result = try await bridge.requestJSON(path: endpoint("stat"))
        } catch DashboardTicketBridgeError.http(status: 404, _) {
            result = try await bridge.requestJSON(path: endpoint("read-text"))
        }
        return (result["path"] as? String).flatMap { Self.isAbsoluteWorkspacePath($0) ? $0 : nil }
    }

    /// A text file's first part, for the Folder tab's viewer.
    func readWorkspaceText(_ path: String, profile: String, far: FarChatOwner? = nil) async throws -> WorkspaceFilePreview {
        guard let bridge = workspaceBridge(farDashboard: workspaceFarDashboardID(far)) else { throw DashboardTicketBridgeError.notReady }
        guard let encoded = DashboardPath.encodedQueryComponent(path) else {
            throw DashboardTicketBridgeError.requestFailed(AppLocalization.string("The workspace path could not be encoded.", table: .chat))
        }
        let result = try await bridge.requestJSON(
            path: DashboardPath.withProfile("/api/fs/read-text?path=\(encoded)", profile: profile)
        )
        return WorkspaceFilePreview(
            resolvedPath: (result["path"] as? String).flatMap { Self.isAbsoluteWorkspacePath($0) ? $0 : nil },
            binary: result["binary"] as? Bool ?? false,
            byteSize: result["byteSize"] as? Int ?? 0,
            language: result["language"] as? String ?? "text",
            mimeType: result["mimeType"] as? String ?? "text/plain",
            text: result["text"] as? String ?? "",
            truncated: result["truncated"] as? Bool ?? false
        )
    }

    /// A folder's entries through Hermes' own listing, for a plugin without
    /// the workspace routes: names only, no sizes or dates.
    func workspaceDirectoryEntries(at path: String, profile: String, far: FarChatOwner? = nil) async throws -> [WorkspaceEntry] {
        guard let bridge = workspaceBridge(farDashboard: workspaceFarDashboardID(far)) else { throw DashboardTicketBridgeError.notReady }
        guard let encodedPath = DashboardPath.encodedQueryComponent(path) else {
            throw DashboardTicketBridgeError.requestFailed(AppLocalization.string("The workspace path could not be encoded.", table: .chat))
        }
        let result = try await bridge.requestJSON(
            path: DashboardPath.withProfile("/api/fs/list?path=\(encodedPath)", profile: profile)
        )
        if let error = result["error"] as? String, !error.isEmpty {
            throw DashboardTicketBridgeError.requestFailed(error)
        }
        return ((result["entries"] as? [[String: Any]]) ?? []).compactMap { item in
            guard let name = item["name"] as? String,
                  let entryPath = item["path"] as? String,
                  !name.isEmpty,
                  !entryPath.isEmpty else { return nil }
            return WorkspaceEntry(name: name, path: entryPath, isDirectory: item["isDirectory"] as? Bool ?? false)
        }.sorted {
            $0.isDirectory != $1.isDirectory
                ? $0.isDirectory
                : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}
