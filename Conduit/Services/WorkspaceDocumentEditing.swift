import Foundation

enum WorkspaceDocumentPolicy {
    static func canEditOriginal(at path: String) -> Bool {
        guard !isEnvironmentFile(path), !GroupRoomFilesClient.isStoredFile(at: path) else { return false }
        let windowsPath = path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
            || path.hasPrefix("\\\\")
        guard windowsPath || path.hasPrefix("/") || path.hasPrefix("~/") else { return true }
        // Resolve spelling lexically; leave symlinks and host mappings to Hermes.
        let spelling = windowsPath ? path.replacingOccurrences(of: "\\", with: "/").lowercased() : path
        var components: [Substring] = []
        for component in spelling.split(separator: "/") {
            switch component {
            case ".": continue
            case "..": _ = components.popLast()
            default: components.append(component)
            }
        }
        let normalized = "/" + components.joined(separator: "/")
        return !isEnvironmentFile(normalized) && !GroupRoomFilesClient.isStoredFile(at: normalized)
    }

    static func matchesEditableTarget(_ resolvedPath: String?, expected: String) -> Bool {
        guard let resolvedPath, resolvedPath == expected else { return false }
        return canEditOriginal(at: resolvedPath)
    }

    static func isEnvironmentFile(_ path: String, resolvedPath: String? = nil) -> Bool {
        func isEnvironmentName(_ path: String) -> Bool {
            let name = AppState.workspaceName(path).lowercased()
            return name == ".env" || name.hasPrefix(".env.") || name == ".envrc"
        }
        return isEnvironmentName(path) || resolvedPath.map(isEnvironmentName) == true
    }

    static func isConfiguration(_ path: String, resolvedPath: String? = nil) -> Bool {
        func isConfigName(_ path: String) -> Bool {
            let name = AppState.workspaceName(path).lowercased()
            let ext = (name as NSString).pathExtension
            return isEnvironmentFile(path) || ["config", "conf", "cfg", "ini", "json", "jsonc", "properties", "toml", "yaml", "yml"].contains(ext)
        }
        return isConfigName(path) || resolvedPath.map(isConfigName) == true
    }

    /// Keep the old config version if the host acknowledges a save without
    /// a date. A later save can then detect a conflict and offer replacement.
    static func versionAfterSave(path: String, resolvedPath: String? = nil, readAt: Date?, savedAt: Date?) -> Date? {
        savedAt ?? (isConfiguration(path, resolvedPath: resolvedPath) ? readAt : nil)
    }

    /// After a save the host acknowledged without a date: the date the
    /// file's folder lists now, trusted only while the text read after it is
    /// still what was saved. Other text is someone else's edit, and nil keeps
    /// the old version, so the next save asks before replacing it (issue 4074).
    static func versionAfterDatelessSave(listed: Date?, textNow: String?, saved: String) -> Date? {
        textNow == saved ? listed : nil
    }

    static func editVersion(path: String, root: String, listing: WorkspaceListing) -> Date? {
        guard AppState.parentWorkspacePath(path) == root else { return nil }
        let name = AppState.workspaceName(path)
        let directory = AppState.normalizedWorkspacePath(listing.path)
        // The host can canonicalize the requested parent (for example, a
        // home or container path). Use only its exact, listed child name.
        return listing.entries.first { entry in
            !entry.isDirectory && entry.name == name
                && AppState.parentWorkspacePath(entry.path).map(AppState.normalizedWorkspacePath) == directory
        }?.modified
    }
}

/// An editor for the original host file, on the bridge and profile that opened
/// the preview. The listing's version is read before the complete UTF-8 text.
@MainActor
struct WorkspaceDocumentEditing {
    nonisolated static let maxBytes = 8 * 1024 * 1024

    struct Draft {
        let original: String
        let version: Date
        let resolvedPath: String
        var text: String
        var hasChanges: Bool { text != original }
    }

    let path: String
    let root: String
    let client: WorkspaceFilesClient
    let resolvePath: () async throws -> String?
    let dataURL: () async -> String?
    let didSave: () -> Void

    func open() async throws -> Draft? {
        let listing = try await client.list(root: root, path: root)
        guard let version = WorkspaceDocumentPolicy.editVersion(path: path, root: root, listing: listing),
              !Task.isCancelled,
              let resolvedPath = try await resolvePath(), WorkspaceDocumentPolicy.canEditOriginal(at: resolvedPath),
              !Task.isCancelled, let data = await dataURL(), !Task.isCancelled else { return nil }
        let decoded = await Task.detached(priority: .userInitiated) {
            MarkdownArtifact.completeText(from: data, maxBytes: Self.maxBytes)
        }.value
        guard let text = decoded, !Task.isCancelled else { return nil }
        return Draft(original: text, version: version, resolvedPath: resolvedPath, text: text)
    }

    /// The file's version after a save the host acknowledged without a date,
    /// read as `open` reads it: the folder's date first, then the whole text.
    /// Nil when the text is no longer what was saved, or can't be read.
    func versionOnHost(holding saved: String) async -> Date? {
        guard let listing = try? await client.list(root: root, path: root),
              let listed = WorkspaceDocumentPolicy.editVersion(path: path, root: root, listing: listing),
              let data = await dataURL() else { return nil }
        let decoded = await Task.detached(priority: .userInitiated) {
            MarkdownArtifact.completeText(from: data, maxBytes: Self.maxBytes)
        }.value
        return WorkspaceDocumentPolicy.versionAfterDatelessSave(listed: listed, textNow: decoded, saved: saved)
    }

    @discardableResult
    func save(_ draft: Draft, replacingChangedFile: Bool = false) async throws -> Date? {
        let resolvedPath = try await resolvePath()
        guard WorkspaceDocumentPolicy.matchesEditableTarget(resolvedPath, expected: draft.resolvedPath) else {
            throw DashboardTicketBridgeError.requestFailed(AppLocalization.string("This file couldn't be opened for editing.", table: .chat))
        }
        let saved = try await client.save(root: root, path: path, content: draft.text,
                                          readAt: replacingChangedFile ? nil : draft.version)
        didSave()
        return saved?.modified
    }
}
