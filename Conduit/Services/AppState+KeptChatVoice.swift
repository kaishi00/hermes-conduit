import Foundation

/// The voice button in a kept chat's composer (the beside pane, a
/// workstream in the Work panel, a chat window): a call runs in the chat on
/// screen, so the chat opens there first, as Swap, the Work panel's Open
/// Chat or a window's Open in Main Window open it, and the call starts once
/// it's open, as the chat's own voice button starts one (Eric 2026-12-06,
/// "Open the chat, then call"; the pane's full composer, stage 4b).
extension AppState {
    enum KeptChatCallOpening: Equatable {
        /// The chat couldn't be opened (its dashboard's kept connection is
        /// gone, or it's no longer kept): no call.
        case refused
        case opening
        /// A chat window's chat, with the main window closed: the caller
        /// opens it to show the chat.
        case opensMainWindow
    }

    /// Opens `chat` in the main column, by the way its pane, panel or
    /// window opens it.
    func openKeptChatForCall(_ chat: BackgroundChat) -> KeptChatCallOpening {
        if let beside = besideChat, beside.state === chat.state {
            swapBesideChat()
            return .opening
        }
        if let work = workBesideChat, work.state === chat.state {
            openWorkBesideInMainColumn()
            return .opening
        }
        // Studio's Room: its chat goes to Conduit's chats, and Studio over the app closes for it.
        if let room = studioRoomChat, room.state === chat.state {
            openStudioRoomChatInChats()
            return .opening
        }
        for ids in windowChatIDs {
            for key in ids.sorted() where windowChat(key)?.state === chat.state {
                return openWindowChatInMainWindow(key) ? .opensMainWindow : .opening
            }
        }
        return .refused
    }

    /// Starts the call in `chat` once it's the chat on screen: the voice
    /// conversation the composer's own button opens, in its profile. It
    /// starts only while that chat, on its own dashboard, is the one on
    /// screen; else it gives up after ten seconds.
    @discardableResult
    func callInKeptChatOnceOpen(_ chat: BackgroundChat) async -> Bool {
        let ids = chat.sessionIDs.union(chat.durableSessionID.map { [$0] } ?? [])
        for _ in 0..<40 {
            guard !Task.isCancelled else { return false }
            if Self.chatOnScreenIsKeptChat(
                activeSessionID: activeSessionId,
                canonicalID: activeSessionId.flatMap { canonicalSessionID(for: $0) },
                openInFlight: explicitSessionOpenRequestID != nil,
                keptIDs: ids,
                dashboardOnScreen: chatOnScreenDashboardID,
                keptDashboard: chat.dashboardID
            ) {
                return await openVoiceConversation(
                    PendingVoiceIntent(profile: chat.profile, startsFreshConversation: false, source: .composer)
                )
            }
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return false
            }
        }
        return false
    }

    /// Whether the chat on screen is the kept one asked to call in: one of
    /// its ids, by the id open or its stored one, with its open settled, on
    /// its own dashboard: one id can name chats on two Hermes (#4053 review,
    /// as isOpenChat).
    nonisolated static func chatOnScreenIsKeptChat(
        activeSessionID: String?,
        canonicalID: String?,
        openInFlight: Bool,
        keptIDs: Set<String>,
        dashboardOnScreen: UUID?,
        keptDashboard: UUID
    ) -> Bool {
        guard !openInFlight, let activeSessionID, dashboardOnScreen == keptDashboard else { return false }
        return keptIDs.contains(activeSessionID) || canonicalID.map(keptIDs.contains) == true
    }
}
