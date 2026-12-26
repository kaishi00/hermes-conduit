//
//  AppState+ChatWindowRestore.swift
//  Conduit
//
//  Chat windows that come back after Conduit quits (issue 931, Eric
//  2026-11-30), on an iPad and a Mac. The system brings a chat window's
//  scene back with its key when Conduit opens again; until now the window
//  found no chat under it and closed. Now each window's chat is kept as it
//  opens and closes, and a window that comes back opens its chat again on
//  its own dashboard and bot, followed as the pane's is, once that
//  dashboard is connected here. On a Mac, where the system may not bring
//  them back itself, the main window opens the ones it didn't. A chat that
//  no longer opens closes its window, and a notice says which.
//

import SwiftUI

/// A chat window kept to open again at the next launch: the scene key it
/// opened as, its chat's ids, its dashboard and bot, and its title.
struct SavedChatWindow: Codable, Equatable {
    let key: String
    let dashboardID: UUID
    let profile: String
    let sessionIDs: [String]
    let durableSessionID: String?
    let title: String
    /// The profile its turns run in, when it's another than `profile`.
    var runsIn: String?
}

/// Where the kept windows and Settings' switch live.
enum SavedChatWindows {
    static let listKey = "conduit.chatWindows.reopenList"
    /// Settings › Appearance › Layout › Reopen Chat Windows: on unless
    /// turned off.
    static let enabledKey = "conduit.chatWindows.reopen"

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func read(_ defaults: UserDefaults = .standard) -> [SavedChatWindow] {
        guard isEnabled(defaults), let data = defaults.data(forKey: listKey),
              let list = try? JSONDecoder().decode([SavedChatWindow].self, from: data) else { return [] }
        return list
    }

    static func write(_ list: [SavedChatWindow], _ defaults: UserDefaults = .standard) {
        guard isEnabled(defaults), !list.isEmpty,
              let data = try? JSONEncoder().encode(Array(list.prefix(AppState.chatWindowLimit))) else {
            defaults.removeObject(forKey: listKey)
            return
        }
        defaults.set(data, forKey: listKey)
    }
}

extension AppState {
    /// The window opened as `key` shows its chat: it's kept to reopen.
    func noteChatWindowShown(_ key: String) {
        guard shownChatWindowKeys.insert(key).inserted else { return }
        rememberChatWindows()
    }

    /// The window opened as `key` closed. While the app is active that's
    /// the user closing it (or a profile or dashboard switch), so it isn't
    /// kept; a quit's windows go once the app has left the foreground, and
    /// stay kept.
    func noteChatWindowGone(_ key: String) {
        guard shownChatWindowKeys.remove(key) != nil, mergedScenePhase == .active else { return }
        forgetChatWindow(key)
        rememberChatWindows()
    }

    /// Keeps the windows showing a chat now, with their chats' current
    /// titles, then the kept ones that haven't come back yet this launch.
    /// Also as the app goes to the background (noteScenePhase), before a
    /// quit closes them.
    func rememberChatWindows() {
        let open: [SavedChatWindow] = shownChatWindowKeys.sorted().compactMap { key in
            guard let chat = windowChat(key) else { return nil }
            let runsIn = keptChatRunsIn(chat)
            return SavedChatWindow(
                key: key,
                dashboardID: chat.dashboardID,
                profile: chat.profile,
                sessionIDs: chat.sessionIDs.sorted(),
                durableSessionID: chat.durableSessionID,
                title: chat.title,
                runsIn: profilesMatch(runsIn, chat.profile) ? nil : runsIn
            )
        }
        let waiting = SavedChatWindows.read().filter { saved in !open.contains { $0.key == saved.key } }
        SavedChatWindows.write(open + waiting)
    }

    /// Settings' switch: off forgets the kept windows, on keeps the ones
    /// open now.
    func setReopenChatWindows(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: SavedChatWindows.enabledKey)
        if on { rememberChatWindows() } else { SavedChatWindows.write([]) }
    }

    /// Whether a window that came back as `key` has a chat to reopen.
    func canReopenChatWindow(_ key: String) -> Bool {
        SavedChatWindows.read().contains { $0.key == key }
    }

    /// The kept windows the system didn't bring back (a Mac's main window
    /// opens them).
    func chatWindowsToReopen() -> [String] {
        SavedChatWindows.read().map(\.key).filter { key in
            !shownChatWindowKeys.contains(key) && !reopeningChatWindowKeys.contains(key)
        }
    }

    /// The dashboard's runtime a kept window's chat opens on: the one on
    /// screen or a kept combined one, connected, on the window's bot. Nil
    /// until then.
    private func runtimeToReopen(_ saved: SavedChatWindow) -> DashboardRuntime? {
        if saved.dashboardID == dashboardIDOnScreen {
            return runtimeOnScreen.isConnected && runtimeOnScreen.activeProfile == saved.profile ? runtimeOnScreen : nil
        }
        guard let kept = keptDashboardRuntimes[saved.dashboardID], kept.client.isConnected,
              (kept.client.profile ?? "default") == saved.profile else { return nil }
        return kept.runtime
    }

    /// Opens the chat of the window that came back as `key` again: waits
    /// for its dashboard to connect here on its bot (up to a minute),
    /// resumes the chat there, and follows it as the window's. False when
    /// it can't, and the window closes: a chat that didn't open says so.
    func reopenChatWindow(_ key: String) async -> Bool {
        guard let saved = SavedChatWindows.read().first(where: { $0.key == key }) else { return false }
        if windowChat(key) != nil { return true }
        guard reopeningChatWindowKeys.insert(key).inserted else { return false }
        defer { reopeningChatWindowKeys.remove(key) }
        let deadline = Date().addingTimeInterval(60)
        var found = runtimeToReopen(saved)
        while found == nil, Date() < deadline, reopeningChatWindowKeys.contains(key), !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: 500_000_000)
            } catch {
                return false
            }
            found = runtimeToReopen(saved)
        }
        guard !Task.isCancelled else { return false }
        // Its window was closed while it waited.
        guard reopeningChatWindowKeys.contains(key) else { return false }
        guard let target = saved.durableSessionID ?? saved.sessionIDs.first else {
            forgetChatWindow(key)
            return false
        }
        // Its dashboard didn't connect on its bot in time (a host down at
        // launch, another bot on screen), or every window is taken: it
        // stays kept for the next launch, and the notice says so.
        guard let runtime = found, windowChatIDs.count < Self.chatWindowLimit else {
            noteChatWindowNotReopened(saved)
            return false
        }
        let resumed: SessionResumeResult
        do {
            resumed = try await actAcrossAwaits(onRuntime: runtime) { () async throws -> SessionResumeResult in
                guard let client else { throw CancellationError() }
                return try await resumeFollowedChat(target, using: client, profile: saved.runsIn ?? saved.profile)
            }
        } catch {
            // Its window was closed during the resume: nothing to say.
            guard reopeningChatWindowKeys.contains(key) else { return false }
            // A dropped connection or a request that ran out of time may
            // work next launch, so the window stays kept; a chat Hermes
            // refused (deleted, or never there) is forgotten.
            if !Self.isPassingReopenFailure(error) { forgetChatWindow(key) }
            noteChatWindowNotReopened(saved)
            return false
        }
        // Signed out, switched or opened another way meanwhile, or its
        // window closed during the resume.
        if windowChat(key) != nil { return true }
        guard reopeningChatWindowKeys.contains(key) else { return false }
        // Its dashboard switched bots or went away, or another window took
        // the last place, while it resumed: it stays kept, and says so.
        guard runtimeToReopen(saved) === runtime, windowChatIDs.count < Self.chatWindowLimit else {
            noteChatWindowNotReopened(saved)
            return false
        }
        let stored = resumed.storedSessionId ?? saved.durableSessionID ?? target
        runtime.conversationIdentityIndex.recordAuthoritative(
            runtimeID: resumed.sessionId,
            durableID: stored,
            profile: saved.profile,
            source: .resume
        )
        let ids = Set(saved.sessionIDs).union([resumed.sessionId, stored, key])
        let state = followedChatState(from: resumed)
        let chat = BackgroundChat(
            sessionIDs: ids,
            durableSessionID: stored,
            title: saved.title,
            dashboardID: saved.dashboardID,
            profile: saved.profile,
            runsIn: saved.runsIn ?? saved.profile,
            isBotChat: false,
            state: state
        )
        windowChatIDs.append(ids)
        windowChatOwners[key] = FarChatOwner(dashboardID: saved.dashboardID, profile: saved.profile)
        backgroundChats = BackgroundChat.adding(chat, to: currentBackgroundChats(), keeping: keptChatIDs)
        besideChatLive.moved(keeping: backgroundChats)
        let reopened = windowChat(key) != nil
        if reopened { await rereadFollowedTurn(resumed, seeded: state, on: runtime, profile: saved.runsIn ?? saved.profile) }
        return reopened
    }

    /// The window waiting to reopen as `key` closed: the reopen stops. As
    /// with a shown window, a close while the window is active is the
    /// user's, and the window isn't kept; a quit's stays kept. It reads the
    /// window's own phase (`windowPhase`): a waiting window never counts in
    /// the merged phase, which with only waiting windows left can be stale
    /// either way (issue 3676). Without one, the merged phase decides.
    func abandonChatWindowReopen(_ key: String, windowPhase: ScenePhase? = nil) {
        reopeningChatWindowKeys.remove(key)
        guard (windowPhase ?? mergedScenePhase) == .active else { return }
        forgetChatWindow(key)
    }

    /// Whether a failed resume may work at the next launch: the connection
    /// dropped or wasn't there, Hermes didn't answer in time, or a chat too
    /// long to resume with its rows whose history couldn't be read just now
    /// (`resumeFollowedChat`).
    nonisolated static func isPassingReopenFailure(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let refusal = error as? RpcError, HermesClient.isResumeTooLongError(refusal) { return true }
        guard let hermes = error as? HermesError else { return false }
        switch hermes {
        case .notConnected, .connectionClosed, .timeout: return true
        case .invalidUrl, .invalidResponse, .steerRejected: return false
        }
    }

    private func noteChatWindowNotReopened(_ saved: SavedChatWindow) {
        showNotice(
            AppLocalization.string("“\(saved.title)” didn’t reopen in its own window.", table: .chat),
            systemImage: "macwindow.badge.plus"
        )
    }

    private func forgetChatWindow(_ key: String) {
        SavedChatWindows.write(SavedChatWindows.read().filter { $0.key != key })
    }
}
