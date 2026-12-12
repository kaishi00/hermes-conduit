import Foundation

/// Export Chat… (desktop issue 1069), from a chat's touch-and-hold menu and
/// its title menu: Hermes' own export of the chat, its row and every
/// message as JSON (`GET /api/sessions/{id}/export`), the file Hermes
/// Desktop's Export session saves and the dashboard's Import reads back,
/// offered in the share sheet to save to Files or send. Conduit for desktop
/// saves the same file where the person picks.
enum ChatExport {
    /// The export route for a chat, in its profile's scope.
    static func path(sessionID: String, profile: String) -> String {
        let encoded = sessionID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? sessionID
        return DashboardPath.withProfile("/api/sessions/\(encoded)/export", profile: profile)
    }

    /// The file's name: the chat's title, safe as a file name, or the start
    /// of its id; as Conduit for desktop names it.
    static func filename(title: String?, sessionID: String) -> String {
        let unsafe = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters)
        let spaced = (title ?? "").unicodeScalars.map { unsafe.contains($0) ? " " : String($0) }.joined()
        var clean = spaced.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        clean = clean.trimmingCharacters(in: CharacterSet(charactersIn: ".")).trimmingCharacters(in: .whitespaces)
        clean = String(clean.prefix(120)).trimmingCharacters(in: .whitespaces)
        if clean.isEmpty {
            let id = String(sessionID.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }.prefix(8))
            clean = "Chat \(id.isEmpty ? "export" : id)"
        }
        return "\(clean).json"
    }
}

extension ChatExport {
    /// Copy Session Reference (desktop#1195): the reference Hermes Desktop's
    /// composer writes and Hermes' `session_search` resolves,
    /// `@session:<profile>/<id>`. No profile known is `default`, as Hermes
    /// Desktop writes it. No host part: Hermes' format can't hold one.
    static func sessionReference(sessionID: String, profile: String?) -> String {
        let profile = profile?.trimmingCharacters(in: .whitespaces) ?? ""
        return "@session:\(profile.isEmpty ? "default" : profile)/\(sessionID)"
    }
}

extension AppState {
    /// A chat's Hermes reference, in the profile it lives in: the row's own
    /// profile on the dashboard on screen (the profile in use, or another
    /// one's under All), and another combined dashboard's row names that
    /// dashboard's own profile.
    func sessionReference(_ session: SessionSummary) -> String {
        let profile = session.combinedDashboardID == nil ? rowProfile(session) : session.profile
        return ChatExport.sessionReference(sessionID: session.durableKey, profile: profile)
    }

    /// Reads the chat's export from its own dashboard and profile and offers
    /// it in the share sheet. False, with a notice, when it couldn't.
    @discardableResult
    func exportSession(_ session: SessionSummary) async -> Bool {
        // Another combined dashboard's chat is read on its own runtime, as
        // Rename and Archive run there.
        if let done = await onCombinedDashboard(of: session, { await exportSession($0) }) { return done }
        let profile = rowProfile(session)
        // One change or export at a time, as Rename and Archive: a second
        // tap while a long chat is read would race the first share sheet.
        guard sessionMutationID == nil else {
            showSessionMutationNotice(AppLocalization.string("Wait for the current conversation change to finish, then try again."))
            return false
        }
        guard let owner = currentDashboardRuntimeOwner() else {
            showSessionMutationNotice(AppLocalization.string("Reconnect to Hermes to export this conversation.", table: .chat))
            return false
        }
        let mutationToken = beginSessionMutation(session.id)
        defer { endSessionMutation(session.id, token: mutationToken) }
        do {
            let export = try await owner.bridge.requestJSON(
                path: ChatExport.path(sessionID: session.id, profile: profile), method: "GET", body: nil)
            let filename = ChatExport.filename(title: session.title, sessionID: session.id)
            // The presenter first: its first use clears the staging folder,
            // which would take the export staged below with it.
            let presenter = MediaPreviewPresenter.shared
            let data = try JSONSerialization.data(withJSONObject: export, options: [.prettyPrinted, .withoutEscapingSlashes])
            let staged = await Task.detached(priority: .userInitiated) {
                MediaPreviewPresenter.stage(data: data, filename: filename)
            }.value
            guard let staged else { throw ChatExportError.unwritable }
            guard presenter.presentShare(stagedFile: staged.file, in: staged.directory) else { throw ChatExportError.unwritable }
            return true
        } catch {
            showSessionMutationNotice(AppLocalization.string("Could not export this conversation: \(UserFacingError.message(for: error))", table: .chat))
            return false
        }
    }
}

private enum ChatExportError: LocalizedError {
    case unwritable
    var errorDescription: String? { AppLocalization.string("Couldn't save the file. Try again.") }
}
