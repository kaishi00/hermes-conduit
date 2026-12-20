import Foundation

/// Adding a bot to a room you host, and taking one out (issue 4704):
/// Group Settings' Members, through Hermes' `groups.members.update`. The
/// host edits an idle room only, writes "joined" and "left" into its log
/// (`room.members_changed`), and a bot added catches up from the room's
/// purpose, notes and recent messages on its first turn.
extension AppState {
    /// Whether the open room's members can be changed here: a room this
    /// Hermes hosts (not another person's copy), on a host that edits
    /// rosters.
    var activeRoomEditsMembers: Bool {
        if let runtime = farRoomRuntime, runtime !== shownRuntime { return act(onRuntime: runtime) { activeRoomEditsMembers } }
        guard let surface = activeRoomSurface, surface.copy == nil, !surface.room.isDisbanded else { return false }
        return groupCapabilities?.supports("groups.members.update") == true
    }

    /// This Hermes' bots that could join the open room: not in it already,
    /// one the host can seat, with an @handle free beside the members'.
    var activeRoomBotsToAdd: [BotProfile] {
        if let runtime = farRoomRuntime, runtime !== shownRuntime { return act(onRuntime: runtime) { activeRoomBotsToAdd } }
        guard activeRoomEditsMembers, let room = activeRoomSurface?.room,
              room.members.count < GroupRoomLimits.maxMembers else { return [] }
        let seated = Self.seatedNames(room.members)
        let seatable = groupCapabilities?.seatableProfiles.map { Set($0.map { $0.lowercased() }) }
        let handles = room.members.compactMap(\.handle)
        // Hidden bots still own their names, but aren't picker choices.
        let roster = shownBotRoster
        let current = Set(roster.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        return roster.filter { bot in
            !bot.isHiddenByMeta && !Self.isSeated(bot, in: seated, current: current)
                && (seatable?.contains(bot.name.lowercased()) ?? true)
                && BotMentions.roomHandle(for: bot, besides: handles) != nil
        }
    }

    /// Every name the room's own bots are in it under: the profile each
    /// joined as (a room keeps the name a bot had when it joined) and its
    /// member id. Not the labels it was shown under: another bot may have
    /// one of those as its name.
    static func seatedNames(_ members: [GroupMember]) -> Set<String> {
        Set(members.filter { !$0.isPeer }.flatMap { member in
            [member.profile, member.memberID].compactMap { $0 }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        })
    }

    /// Whether `bot` is in the room already, under its name now or one it
    /// had: a bot renamed since it joined is still seated (issue 4793). A
    /// name another bot has now (`current`) is that bot's, never an old one's,
    /// so two bots that swapped names read by their names now: the one seated
    /// under its old name is offered again (a rare case, left as is).
    static func isSeated(_ bot: BotProfile, in seated: Set<String>, current: Set<String>) -> Bool {
        let name = bot.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if seated.contains(name) { return true }
        return bot.previousNames.contains {
            let old = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return old != name && !current.contains(old) && seated.contains(old)
        }
    }

    /// Whether a member can be taken out of the open room: one of this
    /// Hermes' bots, in a room that keeps two members after it.
    func activeRoomCanRemove(_ member: GroupMember) -> Bool {
        guard activeRoomEditsMembers, let room = activeRoomSurface?.room else { return false }
        return !member.isPeer && room.members.count > 2
    }

    /// Add `bot` to the open room, or take `member` out of it. `eventID` is
    /// the change's retry key: a retry of the same change reuses it, so the
    /// host doesn't apply it twice. Returns the error to show, or nil once
    /// the host took it.
    func changeActiveRoomMembers(adding bot: BotProfile? = nil, removing member: GroupMember? = nil,
                                 eventID: String, roomID: String) async -> String? {
        // A far room acts on its own dashboard's runtime.
        if let runtime = roomRuntimeToEnter {
            return await actAcrossAwaits(onRuntime: runtime) {
                await changeActiveRoomMembers(adding: bot, removing: member, eventID: eventID, roomID: roomID)
            }
        }
        guard activeRoomEditsMembers, let surface = activeRoomSurface, let client, isConnected else {
            return AppLocalization.string("Connect to Hermes to change this group chat's members.", table: .rooms)
        }
        guard surface.room.roomID == roomID else { return AppLocalization.string("That chat is no longer available.") }
        let room = surface.room
        var kept = room.members
        if let member {
            guard activeRoomCanRemove(member) else {
                return AppLocalization.string("A group chat keeps at least 2 members.", table: .rooms)
            }
            kept.removeAll { $0.identityKey.caseInsensitiveCompare(member.identityKey) == .orderedSame }
        }
        var rows = kept.compactMap(\.rosterRow)
        // A member whose row this app can't send back as the host gave it
        // would be dropped: refuse rather than take it out unasked.
        guard rows.count == kept.count else {
            return AppLocalization.string("This group chat's members can't be changed from this app.", table: .rooms)
        }
        if let bot {
            guard room.members.count < GroupRoomLimits.maxMembers else {
                return AppLocalization.string("A group chat has 6 members at most.", table: .rooms)
            }
            guard let handle = BotMentions.roomHandle(for: bot, besides: kept.compactMap(\.handle)) else {
                return AppLocalization.string(
                    "This bot would take an @handle a member has. Rename one bot's title, then try again.", table: .rooms
                )
            }
            rows.append(["member_id": bot.name, "profile": bot.name, "handle": handle, "display_name": bot.displayLabel])
        }
        let epoch = groupRoomEpoch
        // Where the change was asked from: its answer goes to this
        // dashboard's list and room screen, never to another one shown
        // meanwhile or to a linked copy of the same room.
        let runtime = shownRuntime
        let dashboardID = surface.dashboardID
        let changed: GroupRoom
        do {
            if let operation = groupChatOperations.membersUpdate {
                changed = try await operation(client, room.roomID, eventID, room.revision, rows)
            } else {
                changed = try await client.groupsMembersUpdate(
                    roomID: room.roomID, eventID: eventID, expectedRevision: room.revision, members: rows
                )
            }
        } catch {
            // A refusal may be a room changed elsewhere meanwhile: read it
            // again, so a retry starts from its new members and revision.
            // A room opened again meanwhile reads itself; the refusal is
            // still said either way, never taken for a change made (issue 4794).
            if groupRoomEpoch == epoch { await pollActiveRoomNow(epoch: epoch) }
            return Self.roomMembersRefusal(error)
        }
        // The host took it: the room it answered with goes on screen and in
        // the list even when the room was opened again meanwhile, so Members
        // shows it and doesn't offer the bot again (adoptChangedRoom keeps to
        // the same room on the same dashboard).
        adoptChangedRoom(changed, onRuntime: runtime, dashboardID: dashboardID)
        if groupRoomEpoch == epoch { await pollActiveRoomNow(epoch: epoch) }
        return nil
    }

    /// Take the room the host answered a roster change with: its members
    /// and revision, on screen and in the room list, so Members shows the
    /// change and the next one sends the new revision. With `runtime` and
    /// `dashboardID` (an answer that came back across an await), the list
    /// is that dashboard's and the screen takes it only while it still
    /// shows that dashboard's hosted room (in place too, while another
    /// dashboard is selected), not a linked copy of it.
    func adoptChangedRoom(_ changed: GroupRoom, onRuntime runtime: DashboardRuntime? = nil, dashboardID: UUID? = nil) {
        act(onRuntime: runtime ?? shownRuntime) {
            if let index = groupRooms.firstIndex(where: { $0.roomID == changed.roomID }),
               groupRooms[index].revision <= changed.revision {
                groupRooms[index] = changed
            }
        }
        guard let surface = activeRoomSurface, surface.room.roomID == changed.roomID,
              surface.room.revision <= changed.revision else { return }
        if let dashboardID, surface.dashboardID != dashboardID || surface.copy != nil { return }
        activeRoomSurface = GroupRoomSurface(dashboardID: surface.dashboardID, room: changed, copy: surface.copy)
    }

    /// What a refused roster change says, in the words Hermes' reasons mean.
    static func roomMembersRefusal(_ error: Error) -> String {
        switch (error as? RpcError)?.reason {
        case "room_membership_busy":
            return AppLocalization.string(
                "The room is busy. Members can change once nobody in it is answering.", table: .rooms
            )
        case "runtime_coordination_required":
            return AppLocalization.string(
                "Hermes' group chat worker isn't running. Restart the Hermes gateway and try again.", table: .rooms
            )
        case let reason? where reason.contains("revision") || reason.contains("conflict"):
            return AppLocalization.string(
                "The room's members changed somewhere else just now. Try again.", table: .rooms
            )
        default:
            return AppLocalization.string("Could not change the members: \(UserFacingError.message(for: error))", table: .rooms)
        }
    }
}
