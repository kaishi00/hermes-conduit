//
//  AppState+ChatWindows.swift
//  Conduit
//
//  A chat in a window of its own, on an iPad and a Mac (all-live stage 2).
//  The window shows a chat as the pane beside the open chat does
//  (AppState+BesideChat.swift): a followed copy with its own ChatState,
//  live from the events Hermes sends for it. A chat gets there from the
//  pane, so it has been on screen in this connection and Hermes streams
//  its turns here. The window only shows; Open in Main Window brings the
//  chat back to the chat's own column to write in.
//

import SwiftUI

extension AppState {
    /// How many chats have windows of their own at once.
    nonisolated static let chatWindowLimit = 3

    /// Every id of a chat on show away from the chat's own column: the
    /// pane's, the Work panel's workstream and each window's. Those chats stay followed with no reply
    /// running. Nil with none.
    var keptChatIDs: Set<String>? {
        let all = windowChatIDs.reduce((besideChatIDs ?? []).union(workBeside?.ids ?? []).union(studioRoom?.ids ?? [])) { $0.union($1) }
        return all.isEmpty ? nil : all
    }

    /// Whether `chat` is currently kept on show in the beside pane or a chat
    /// window, matching its own dashboard and profile against the pane/window
    /// owner.
    func isKeptChat(_ chat: BackgroundChat) -> Bool {
        isKeptChat(dashboardID: chat.dashboardID, profile: chat.profile, answering: chat.sessionIDs)
    }

    /// Whether a conversation on `(dashboardID, profile)` answering to `ids`
    /// is currently held in the beside pane or any chat window.
    func isKeptChat(dashboardID: UUID?, profile: String, answering ids: Set<String>) -> Bool {
        if let besideChatIDs, !besideChatIDs.isDisjoint(with: ids) {
            let ownerDashboard = besideChatOwner?.dashboardID ?? dashboardIDOnScreen
            let ownerProfile = besideChatOwner?.profile ?? runtimeOnScreen.activeProfile
            if dashboardID == ownerDashboard && profile == ownerProfile { return true }
        }
        if isWorkBesideChat(dashboardID: dashboardID, profile: profile, answering: ids) { return true }
        if isStudioRoomChat(dashboardID: dashboardID, profile: profile, answering: ids) { return true }
        return windowChatIDs.contains { windowIDs in
            guard !windowIDs.isDisjoint(with: ids) else { return false }
            let owner = windowOwner(forWindowIDs: windowIDs)
            let ownerDashboard = owner?.dashboardID ?? dashboardIDOnScreen
            let ownerProfile = owner?.profile ?? runtimeOnScreen.activeProfile
            return dashboardID == ownerDashboard && profile == ownerProfile
        }
    }

    private func windowOwner(forWindowIDs windowIDs: Set<String>) -> FarChatOwner? {
        for key in windowIDs {
            if let owner = windowChatOwners[key] { return owner }
        }
        return nil
    }

    private func windowIndex(forKey key: String) -> Int? {
        let expectedOwner = windowChatOwners[key]
        return windowChatIDs.firstIndex { windowIDs in
            windowIDs.contains(key) && windowOwner(forWindowIDs: windowIDs) == expectedOwner
        }
    }

    /// The chat on show in the pane or a window that answers to
    /// `sessionID`, of the dashboard in scope: matching its owning profile
    /// when local or on a kept dashboard, or by a runtime id Hermes bound
    /// to it since.
    func keptChat(answering sessionID: String) -> BackgroundChat? {
        guard keptChatIDs != nil,
              let index = backgroundChats.firstIndex(where: {
                  $0.dashboardID == activeDashboardID && isKeptChat($0) && $0.answers(to: sessionID)
              }) ?? followedChatIndex(reboundTo: sessionID) else { return nil }
        let chat = backgroundChats[index]
        guard chat.dashboardID == activeDashboardID, isKeptChat(chat) else { return nil }
        return chat
    }

    /// The chat the window opened as `key` draws. Nil once its chat is
    /// followed no longer, or after a relaunch until its chat reopens
    /// (AppState+ChatWindowRestore.swift): the window closes.
    func windowChat(_ key: String) -> BackgroundChat? {
        guard let index = windowIndex(forKey: key) else { return nil }
        let ids = windowChatIDs[index]
        let owner = windowChatOwners[key] ?? windowOwner(forWindowIDs: ids)
        let ownerDashboard = owner?.dashboardID ?? dashboardIDOnScreen
        let ownerProfile = owner?.profile ?? runtimeOnScreen.activeProfile
        return backgroundChats.first {
            $0.dashboardID == ownerDashboard && $0.profile == ownerProfile
                && !$0.sessionIDs.isDisjoint(with: ids)
        }
    }

    /// Whether the pane's chat can move to a window of its own.
    var canMoveBesideChatToWindow: Bool {
        besideChat != nil && windowChatIDs.count < Self.chatWindowLimit
    }

    /// Hands the pane's chat to a window: the pane closes, and the chat
    /// goes on being followed. Returns what the window opens as.
    func moveBesideChatToWindow() -> String? {
        guard canMoveBesideChatToWindow, let chat = besideChat, let ids = besideChatIDs,
              let target = chat.durableSessionID ?? chat.sessionIDs.sorted().first else { return nil }
        if let owner = besideChatOwner {
            let key = "\(owner.dashboardID.uuidString)/\(owner.profile)/\(target)"
            windowChatIDs.append(ids.union(chat.sessionIDs).union([key]))
            windowChatOwners[key] = owner
            besideChatIDs = nil
            besideChatOwner = nil
            return key
        }
        windowChatIDs.append(ids.union(chat.sessionIDs))
        besideChatIDs = nil
        return target
    }

    /// The window opened as `key` closed. Its chat goes on being followed
    /// only while a reply still runs in it.
    func closeChatWindow(_ key: String) {
        guard let index = windowIndex(forKey: key) else {
            windowChatOwners.removeValue(forKey: key)
            return
        }
        let ids = windowChatIDs.remove(at: index)
        let owner = windowChatOwners.removeValue(forKey: key) ?? windowOwner(forWindowIDs: ids)
        if let owner {
            for windowKey in ids where windowChatOwners[windowKey] == owner {
                windowChatOwners.removeValue(forKey: windowKey)
            }
        }
        letGoOfIdleFollowedChat(
            answering: ids,
            dashboardID: owner?.dashboardID ?? dashboardIDOnScreen,
            profile: owner?.profile ?? runtimeOnScreen.activeProfile
        )
    }

    /// Opens a window's chat in the chat's own column, where it can be
    /// written to, and shows it there, whatever the main window showed
    /// (Tasks, Settings, the list alone). Landing there lets go of the
    /// followed copy, and the window closes. True when no main window is
    /// open, so the caller opens one first: closing the chat window would
    /// otherwise leave nothing showing the chat.
    @discardableResult
    func openWindowChatInMainWindow(_ key: String) -> Bool {
        guard let chat = windowChat(key),
              let target = chat.durableSessionID ?? chat.sessionIDs.sorted().first else { return false }
        let owner = windowChatOwners[key] ?? windowIndex(forKey: key).flatMap { windowOwner(forWindowIDs: windowChatIDs[$0]) }
        guard openKeptChatInMainColumn(target: target, owner: owner, onFailure: nil) else { return false }
        // Uncovering the chat pushes it in the shell (V2Shell's showSidebar).
        showSidebar = false
        let opensMainWindow = windowScenePhases[Self.mainWindowScene] == nil
        // The window that opens starts on the list unless told otherwise.
        mainWindowOpensChat = opensMainWindow
        return opensMainWindow
    }

    /// A profile or dashboard switch: the pane and every chat window
    /// close. The chats there are the outgoing one's.
    func closeKeptChats() {
        closeBesideChat()
        closeWorkBeside()
        letGoOfStudioRoomChat()
        let windows = windowChatIDs
        let owners = windowChatOwners
        guard !windows.isEmpty || !owners.isEmpty else { return }
        windowChatIDs = []
        windowChatOwners = [:]
        for ids in windows {
            let owner = ids.lazy.compactMap { owners[$0] }.first
            letGoOfIdleFollowedChat(
                answering: ids,
                dashboardID: owner?.dashboardID ?? dashboardIDOnScreen,
                profile: owner?.profile ?? runtimeOnScreen.activeProfile
            )
        }
    }

    /// Closes the beside pane and any chat windows owned by `dashboardID`
    /// when its kept runtime drops. Local and other kept dashboards' chats
    /// stay open.
    func closeKeptChats(of dashboardID: UUID) {
        if besideChatOwner?.dashboardID == dashboardID {
            closeBesideChat()
        }
        if workBeside?.owner?.dashboardID == dashboardID {
            closeWorkBeside()
        }
        let owners = windowChatOwners
        let matchingKeys = Set(owners.filter { $0.value.dashboardID == dashboardID }.keys)
        guard !matchingKeys.isEmpty else { return }
        var kept: [Set<String>] = []
        var removed: [(Set<String>, String?)] = []
        for ids in windowChatIDs {
            if ids.isDisjoint(with: matchingKeys) {
                kept.append(ids)
            } else {
                let profile = ids.lazy.compactMap { owners[$0]?.profile }.first
                removed.append((ids, profile))
            }
        }
        for key in matchingKeys {
            windowChatOwners.removeValue(forKey: key)
        }
        if removed.isEmpty == false {
            windowChatIDs = kept
            for (ids, profile) in removed {
                letGoOfIdleFollowedChat(answering: ids, dashboardID: dashboardID, profile: profile)
            }
        }
    }

    /// The main window's scene key in `windowScenePhases`.
    static let mainWindowScene = "main"

    /// A window's scene phase changed, or a chat window closed (nil). The
    /// app's lifecycle (handleScenePhase) follows the most active of its
    /// windows: a chat window on screen keeps the connection and its chat
    /// live while the main window is behind it, and the app is in the
    /// background only once every window is. With the main window alone,
    /// its own phase, as before.
    func noteScenePhase(_ phase: ScenePhase?, scene: String) {
        // Any window leaving inactive (to active or the background, or going
        // away) ends an unlock's hold, whether or not the merged phase
        // changes: a chat window still inactive keeps it inactive across the
        // main window's trip to the background and back, a later stretch
        // the unlock never covered.
        if phase != .inactive { biometricUnlockAwaitsActive = false }
        if let phase {
            windowScenePhases[scene] = phase
        } else {
            windowScenePhases.removeValue(forKey: scene)
        }
        guard let merged = Self.mergedScenePhase(Array(windowScenePhases.values)),
              merged != mergedScenePhase else { return }
        mergedScenePhase = merged
        // Leaving the foreground keeps the chat windows open now, so a quit
        // that follows reopens them at the next launch (issue 931).
        if merged == .background { rememberChatWindows() }
        handleScenePhase(merged)
    }

    /// A window's phase from before any phase was handled (the main
    /// window's first frame at launch): counted with the others from now,
    /// without the steps a change runs. Its first change runs them, as it
    /// did before. Once a phase was handled, `noteScenePhase` instead.
    func countScenePhaseBeforeAnyHeard(_ phase: ScenePhase, scene: String) {
        guard mergedScenePhase == nil else {
            noteScenePhase(phase, scene: scene)
            return
        }
        windowScenePhases[scene] = phase
        // A first frame already active ends an unlock's hold as a change does.
        if phase != .inactive { biometricUnlockAwaitsActive = false }
    }

    /// A Face ID unlock just passed: while the scene isn't active yet (iOS
    /// keeps it inactive for a moment after its prompt), the privacy shield
    /// stays down. The phases counted before any was handled count too, so
    /// an unlock in a scene already active arms nothing.
    func noteBiometricUnlockPassed() {
        let phase = mergedScenePhase ?? Self.mergedScenePhase(Array(windowScenePhases.values))
        // Only the prompt's own inactive stretch (or a launch's, with no
        // phase yet): an unlock landing while away holds nothing for the return.
        guard phase == .inactive || phase == nil else { return }
        biometricUnlockAwaitsActive = true
        biometricUnlockHolds &+= 1
        let hold = biometricUnlockHolds
        let limit = biometricUnlockHoldLimit
        // Bounded: the app switcher opened before the scene came back is
        // inactive too, and isn't told apart from the prompt's ending.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            guard let self, self.biometricUnlockHolds == hold else { return }
            self.biometricUnlockAwaitsActive = false
        }
    }

    /// The most active of `phases`: active, then inactive, then background.
    nonisolated static func mergedScenePhase(_ phases: [ScenePhase]) -> ScenePhase? {
        if phases.contains(.active) { return .active }
        if phases.contains(.inactive) { return .inactive }
        return phases.isEmpty ? nil : .background
    }

    /// A window closes once its chat is followed no longer: opened in the
    /// chat's own column, or deleted.
    func closeChatWindowsWithoutTheirChats() {
        var next: [Set<String>] = []
        var liveKeys: Set<String> = []
        for ids in windowChatIDs {
            let owner = windowOwner(forWindowIDs: ids)
            let ownerDashboard = owner?.dashboardID ?? dashboardIDOnScreen
            let ownerProfile = owner?.profile ?? runtimeOnScreen.activeProfile
            let stillFollowed = backgroundChats.contains {
                $0.dashboardID == ownerDashboard && $0.profile == ownerProfile && !$0.sessionIDs.isDisjoint(with: ids)
            }
            if stillFollowed {
                next.append(ids)
                liveKeys.formUnion(ids)
            }
        }
        if next.count != windowChatIDs.count { windowChatIDs = next }
        let prunedOwners = windowChatOwners.filter { liveKeys.contains($0.key) }
        if prunedOwners != windowChatOwners { windowChatOwners = prunedOwners }
    }
}
