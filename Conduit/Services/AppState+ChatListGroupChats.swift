import Foundation

/// A group chat in the Chats list's Group Chats section (desktop#2649):
/// one this dashboard hosts, one someone else hosts, or another combined
/// dashboard's, as Bots Home lists them.
struct ChatListGroupChat: Identifiable, Equatable {
    enum Kind: Equatable {
        case hosted(GroupRoom)
        case copy(RoomCopy)
        case far(CombinedRoomTile)
    }

    let kind: Kind
    /// Messages since the user last had it on screen.
    var isUnread = false
    /// The room beside the list, on a wide window.
    var isOpen = false

    /// Its kind too: a room id is unique only on its host.
    var id: String {
        switch kind {
        case .hosted(let room): return "hosted|\(room.roomID)"
        case .copy(let copy): return "copy|\(copy.id)"
        case .far(let tile): return tile.id
        }
    }

    var name: String {
        switch kind {
        case .hosted(let room): return room.name
        case .copy(let copy): return copy.name
        case .far(let tile): return tile.name
        }
    }

    var roomID: String {
        switch kind {
        case .hosted(let room): return room.roomID
        case .copy(let copy): return copy.roomID
        case .far(let tile): return tile.roomID
        }
    }

    /// The combined dashboard it's on; nil: the one on screen.
    var farDashboardID: UUID? {
        if case .far(let tile) = kind { return tile.dashboardID }
        return nil
    }

    /// The section's heading, Bots Home's words for it.
    static var sectionTitle: String { AppLocalization.string("Group Chats", table: .bots) }

    /// The rows the section lists before Show more, so the chats under it
    /// stay in sight.
    static let shownFirst = 3

    /// What the filters and the search leave of `chats`. Dashboards
    /// narrows them and Unread keeps the unread ones, beside another status
    /// too, as chats match any chosen status; any other filter is about
    /// chats, and hides them all. A search finds them by name.
    static func matching(
        _ chats: [ChatListGroupChat],
        selection: V2FilterSelection,
        activeDashboardID: UUID?,
        query: String
    ) -> [ChatListGroupChat] {
        let unreadOnly = selection.contains(.unread)
        guard selection.filters.allSatisfy({ $0.dashboardID != nil || (unreadOnly && $0.isStatus) }) else { return [] }
        let dashboards = selection.dashboards
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return chats.filter { chat in
            if !dashboards.isEmpty {
                guard let id = chat.farDashboardID ?? activeDashboardID, dashboards.contains(id) else { return false }
            }
            if unreadOnly, !chat.isUnread { return false }
            return words.isEmpty || chat.name.matchesChatSearch(words)
        }
    }

    /// The rows drawn before Show more, in order: the first few, and past
    /// them each one unread or open, so neither is ever behind it.
    static func preview(_ chats: [ChatListGroupChat]) -> [ChatListGroupChat] {
        chats.enumerated()
            .filter { $0.offset < shownFirst || $0.element.isUnread || $0.element.isOpen }
            .map(\.element)
    }
}

extension AppState {
    /// The group chats of whose chats the list shows, in Bots Home's order.
    /// A room belongs to its dashboard, not to one profile: each of this
    /// dashboard's profiles lists its rooms, All the other combined
    /// dashboards' too, and another dashboard's profile its dashboard's.
    func chatListGroupChats(openRoomID: String?) -> [ChatListGroupChat] {
        let around = isAllProfilesChatsOn ? combinedRoomTilesAroundThisDashboard : (before: [], after: [])
        func far(_ tile: CombinedRoomTile) -> ChatListGroupChat {
            ChatListGroupChat(kind: .far(tile), isUnread: isCombinedRoomUnread(tile), isOpen: tile.roomID == openRoomID)
        }
        if let focus = chatsFarProfileInEffect {
            return (around.before + around.after).filter { $0.dashboardID == focus.dashboardID }.map(far)
        }
        var chats = around.before.map(far)
        chats += shownGroupRooms.map { room in
            ChatListGroupChat(kind: .hosted(room), isUnread: isGroupRoomUnread(room), isOpen: room.roomID == openRoomID)
        }
        if shownGroupChatsAvailable {
            chats += shownLinkedRoomCopyRows.map { ChatListGroupChat(kind: .copy($0), isOpen: $0.roomID == openRoomID) }
        }
        return chats + around.after.map(far)
    }

    /// Mark all as read, for the group chats the list shows: each read up to
    /// its newest message, in its own dashboard's ledger. One whose
    /// dashboard isn't connected keeps its dot, as its chats do.
    func markChatListGroupChatsRead() {
        for chat in chatListGroupChats(openRoomID: nil) where chat.isUnread {
            switch chat.kind {
            case .hosted(let room):
                markGroupRoomRead(room)
            case .far(let tile):
                guard let runtime = keptDashboardRuntimes[tile.dashboardID]?.runtime else { continue }
                // Only the dashboard on screen publishes its own changes.
                objectWillChange.send()
                act(onRuntime: runtime) { markGroupRoomRead(tile.room) }
            case .copy:
                continue
            }
        }
    }

    private func markGroupRoomRead(_ room: GroupRoom) {
        guard let latest = room.latestSeq else { return }
        noteRoomRead(room.roomID, seq: latest)
    }

    /// While the Chats list shows: its group chats are read again once a
    /// minute, with the Bots tab in the bar or not. A list Bots Home or
    /// the tab's dot (`runTabMarksPoll`) read just now is left at that.
    func runChatListGroupChatsPoll() async {
        while !Task.isCancelled {
            if isConnected {
                switch groupChatPhase {
                // One that failed is asked for again too.
                case .idle, .failed:
                    await refreshGroupChatSupport()
                default:
                    if !groupRoomsReadForTabMark() { await refreshGroupRooms() }
                    // The rooms someone else hosts, which that read leaves out.
                    if groupChatPhase == .available { await refreshLinkedRoomCopies() }
                }
                if isAllProfilesChatsOn { await readOtherCombinedDashboardsRooms() }
                await syncBotsReadEverywhere(maxAge: Self.botsHomeUnreadEvery - 1)
            }
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .seconds(PollCadence.stretched(Self.botsHomeUnreadEvery, by: deviceConditions())))
        }
    }

    private func groupRoomsReadForTabMark(now: Date = Date()) -> Bool {
        guard let at = botsHomeUnreadReadAt, botsHomeUnreadReadFor == dashboardIDOnScreen else { return false }
        return now.timeIntervalSince(at) < Self.botsHomeUnreadEvery - 1
    }
}
