//
//  AppState+CombinedChats.swift
//  Conduit
//
//  All-live stage 4b: the Chats list shows every combined dashboard's
//  chats. Each other dashboard's newest are read through its kept
//  connection, every one of its profiles, and merged into the list by
//  last activity, each row marked with its dashboard's badge. A tap
//  switches to that dashboard (through the kept connection, no sign-in)
//  and opens the chat, as a notification from it does.
//

import Foundation

/// Another combined dashboard's newest chats, with what they were read
/// through and when.
struct CombinedDashboardChats: Equatable {
    let bridge: ObjectIdentifier
    /// Every profile read there, in that dashboard's order. Each row
    /// names its own.
    let profiles: [String]
    var sessions: [SessionSummary]
    let at: Date
    /// When a switch seeded it from the list on screen (`at` is then long
    /// ago, so the next pass reads anew): a read started before this
    /// can't overwrite it (#2644 review).
    var seededAt: Date? = nil
    /// Its cron runs' ids, read only to tell one Hermes saved twice (issue
    /// 2761): the dashboard on screen counts its own cron rows, so this one's
    /// count too. Read once per connection and again every half hour, as a
    /// cron run's id never changes.
    var cronIDs: Set<String> = []
    var cronAt: Date? = nil
    /// Profiles whose read failed with nothing read before to keep: the
    /// widgets keep what they last stored for them rather than an empty
    /// list (issue 3034).
    var unreadProfiles: Set<String> = []
}

extension AppState {
    /// How many of another dashboard's newest chats the list shows.
    static let combinedDashboardChatsLimit = 50

    /// How long another dashboard's chats stand before the poll reads them
    /// again. A pull on the list reads them at once.
    static let combinedDashboardChatsMaxAge: TimeInterval = 60

    /// How long another dashboard's cron ids stand, and how many of each
    /// profile's newest are read (identity evidence only, issue 2761).
    static let combinedDashboardCronMaxAge: TimeInterval = 30 * 60
    static let combinedDashboardCronLimit = 20

    /// Reads each other combined dashboard's newest chats, every one of its
    /// profiles (Eric, 2026-11-16: All combines all of it), through its
    /// kept connection. Quiet on failure: a profile that can't be read
    /// keeps what it showed, and a dashboard let go or opened says nothing
    /// more. `only`: that dashboard's alone (its own `sessions.changed`).
    /// `forCar`: CarPlay's list of that dashboard's agent's chats asked,
    /// so it reads while the car's voice screen is up with the phone's
    /// scene in the background, as the car's own reads do.
    func readOtherCombinedDashboardsChats(force: Bool = false, only: UUID? = nil, forCar: Bool = false, now: Date = Date()) async {
        var mayRead: Bool { isSceneActive || (forCar && isCarPlayVoiceSurfaceActive) }
        let kept = keptDashboardRuntimes.filter {
            isInCombinedGroup($0.key) && $0.key != activeDashboardID && (only == nil || $0.key == only)
        }
        // One that dropped by itself keeps its last list until it's back;
        // out of the group or opened here, it goes.
        let gone = combinedDashboardChats.keys.filter { !isInCombinedGroup($0) || $0 == activeDashboardID }
        if !gone.isEmpty { combinedDashboardChats = combinedDashboardChats.filter { !gone.contains($0.key) } }
        dropFarChatMarksOutsideTheGroup()
        // Siri, Spotlight and the widgets know them too, once per pass,
        // however it ends.
        var wroteAny = false
        defer { if wroteAny { publishCombinedWidgetWorkspaces() } }
        for (id, runtime) in kept.sorted(by: { $0.value.keptAt < $1.value.keptAt }) {
            guard mayRead else { return }
            let bridge = ObjectIdentifier(runtime.bridge)
            // No profile list to be had (a reconnect lost it and the read
            // failed): the profiles it listed last, so none of them drops.
            let listed = await keptDashboardProfileNames(id, runtime)
            let profiles = listed
                ?? combinedDashboardChats[id].flatMap { $0.profiles.isEmpty ? nil : $0.profiles }
                ?? [rememberedActiveProfile(for: id) ?? "default"]
            guard keptDashboardRuntimes[id]?.bridge === runtime.bridge else { continue }
            // Its chats' Done marks and mutes, at their own intervals: its
            // rows show them, and its chat's menu changes them, in place.
            refreshFarChatMarks(id, profiles: profiles, force: force, now: now)
            // Its chat on screen's resume, refused when its connection came
            // back (the socket couldn't go to the chat's profile then), is
            // asked again.
            if farChatResumeOwedAfterCallStart == id, !farCallStartHolds(dashboard: id) { resumeFarChatAfterReconnect(id) }
            // A profile its Hermes no longer lists leaves Siri, Spotlight and
            // the widgets once the list says so, whether or not its chats
            // are read on this pass (issue 3034).
            if let listed, listed != combinedDashboardChats[id]?.profiles {
                retainWidgetProfiles(Set(listed), dashboardID: id)
            }
            if !force, let last = combinedDashboardChats[id], last.bridge == bridge, last.profiles == profiles,
               now.timeIntervalSince(last.at) < Self.combinedDashboardChatsMaxAge {
                // Its guests' names and Private chats don't wait for the chats' minute, also when its plugin's
                // report is missing but its guests were read before.
                let known = guestPrivateSessions[id]
                if servesGuests(onFarDashboard: id) || known != nil,
                   await readFarGuestChats(id, runtime.bridge, now: now), let hidden = guestPrivateSessions[id] {
                    if combinedDashboardChats[id]?.sessions.contains(where: { GuestsClient.isPrivate($0, in: hidden) }) == true {
                        combinedDashboardChats[id]?.sessions.removeAll { GuestsClient.isPrivate($0, in: hidden) }
                        wroteAny = true
                    }
                    // A widget can name one that isn't in this list.
                    if hidden != known { wroteAny = true }
                }
                continue
            }
            var sessions: [SessionSummary] = []
            var unread: Set<String> = []
            var answered = false
            var stale = false
            for profile in profiles {
                guard mayRead else { return }
                let path = profileSessionsPath(profile, limit: Self.combinedDashboardChatsLimit)
                let response = try? await readKeptDashboardJSON(runtime.bridge, path: path)
                // Let go, opened, or out of the group while the read was
                // out, or a read started later (or a switch's seed) already
                // stored its answer: this one is stale.
                guard keptDashboardRuntimes[id]?.bridge === runtime.bridge, activeDashboardID != id,
                      isInCombinedGroup(id),
                      !(combinedDashboardChats[id].map { $0.at > now || ($0.seededAt.map { $0 > now } ?? false) } ?? false) else {
                    stale = true
                    break
                }
                // An answer with no list (an error body) is a failed read:
                // that profile keeps what it shows now, the list kept
                // through a reconnect or an overlapping read's included.
                guard let batch = response?["sessions"] as? [Any] else {
                    let kept = combinedDashboardChats[id]?.sessions.filter { profilesMatch($0.profile ?? "", profile) } ?? []
                    sessions = V2FilterSelection.mergedByRecency(sessions, kept)
                    // Never read on this connection: not known to be empty.
                    // A profile newly listed counts as never read too.
                    if kept.isEmpty, combinedDashboardChats[id]?.unreadProfiles.contains(profile) ?? true
                        || combinedDashboardChats[id]?.bridge != bridge
                        || !(combinedDashboardChats[id]?.profiles.contains(profile) ?? false) {
                        unread.insert(profile)
                    }
                    continue
                }
                answered = true
                let rows = Self.dashboardOwnedSessions(batch, profile: profile).map { row -> SessionSummary in
                    var row = row
                    row.combinedDashboardID = id
                    return row
                }
                sessions = V2FilterSelection.mergedByRecency(sessions, rows)
            }
            // No chat read answered, but its Hermes listed its profiles: the
            // kept list drops the ones it no longer lists, and the widgets
            // publish without them now, and reads the new ones on the next
            // pass.
            if !stale, !answered, let listed, let last = combinedDashboardChats[id], last.profiles != listed {
                combinedDashboardChats[id] = Self.combinedChats(last, keepingProfiles: listed, unread: unread, at: now)
                endFarFocusesNoLongerListed(on: id)
                wroteAny = true
            }
            guard !stale, answered else { continue }
            // Its cron runs' ids, so it counts them as the dashboard on
            // screen does (issue 2761). Kept from the last read on this
            // connection while fresh.
            let last = combinedDashboardChats[id].flatMap { $0.bridge == bridge ? $0 : nil }
            var cronIDs = last?.cronIDs ?? []
            var cronAt = last?.cronAt
            if cronAt.map({ now.timeIntervalSince($0) >= Self.combinedDashboardCronMaxAge }) ?? true {
                var read: Set<String> = []
                // Replaced only when every profile answers, so one that
                // failed keeps the evidence it gave last (#2800 review).
                var cronAnswered = true
                for profile in profiles {
                    guard mayRead else { return }
                    let path = cronSessionsPath(profile, limit: Self.combinedDashboardCronLimit)
                    guard let batch = (try? await readKeptDashboardJSON(runtime.bridge, path: path))?["sessions"] as? [Any] else {
                        cronAnswered = false
                        continue
                    }
                    read.formUnion(Self.dashboardOwnedSessions(batch, profile: profile)
                        .flatMap { [$0.id, $0.storedSessionId].compactMap { $0 } })
                }
                guard keptDashboardRuntimes[id]?.bridge === runtime.bridge, activeDashboardID != id,
                      isInCombinedGroup(id),
                      !(combinedDashboardChats[id].map { $0.at > now || ($0.seededAt.map { $0 > now } ?? false) } ?? false) else {
                    continue
                }
                if cronAnswered {
                    cronIDs = read
                    cronAt = now
                }
            }
            // Its Private guests' chats, which the merged list leaves out as
            // the dashboard on screen does (design: Private guests).
            if await readFarGuestChats(id, runtime.bridge, now: now) {
                guard keptDashboardRuntimes[id]?.bridge === runtime.bridge, activeDashboardID != id,
                      isInCombinedGroup(id),
                      !(combinedDashboardChats[id].map { $0.at > now || ($0.seededAt.map { $0 > now } ?? false) } ?? false) else {
                    continue
                }
            }
            // Kept without them, so every surface that reads the kept list
            // (widgets, Spotlight, Siri, the inbox) leaves them out too.
            let hidden = guestPrivateSessions[id] ?? []
            sessions = sessions.filter { !GuestsClient.isPrivate($0, in: hidden) }
            combinedDashboardChats[id] = CombinedDashboardChats(
                bridge: bridge,
                profiles: profiles,
                sessions: sessions,
                at: now,
                cronIDs: cronIDs,
                cronAt: cronAt,
                unreadProfiles: unread
            )
            endFarFocusesNoLongerListed(on: id)
            // A profile whose saved order is still owed its host goes along
            // even with no pinned chat left, so the retry reaches it.
            let pinnedProfiles = Array(Set(
                sessions.filter { $0.isPinned == true }.map { $0.profile ?? "default" }
                    + farPinnedOrderUploadProfiles(dashboardID: id, among: profiles)
            ))
            if !pinnedProfiles.isEmpty {
                await readFarPinnedChatOrders(dashboardID: id, bridge: runtime.bridge, profiles: pinnedProfiles)
            }
            // Its chats' categories, once per connection (issue 3899).
            await readFarChatCategories(dashboardID: id, bridge: runtime.bridge)
            wroteAny = true
        }
    }

    /// Another combined dashboard's Private guests' chats, and who started
    /// its Shared ones. At most every 10 s; a failed read keeps what was
    /// known. False when it wasn't time to ask.
    @discardableResult
    private func readFarGuestChats(_ id: UUID, _ bridge: DashboardTicketBridge, now: Date) async -> Bool {
        guard guestPrivateReadAt[id].map({ now.timeIntervalSince($0) >= 10 }) ?? true else { return false }
        guestPrivateReadAt[id] = now
        let generation = (guestPrivateReadGeneration[id] ?? 0) + 1
        guestPrivateReadGeneration[id] = generation
        if let response = try? await readKeptDashboardJSON(bridge, path: GuestsClient.path),
           keptDashboardRuntimes[id]?.bridge === bridge, activeDashboardID != id,
           let listed = response["private_sessions"] as? [String] {
            applyGuestPrivateSessions(Set(listed), starters: GuestsClient.starters(response), dashboard: id, generation: generation)
        }
        return true
    }

    /// The other combined dashboards' chats the Chats list merges in,
    /// newest first. Only while the dashboard on screen is in the group,
    /// and none whose id the list already holds (one Hermes saved twice).
    func otherCombinedDashboardsChats(excluding listed: Set<String>) -> [SessionSummary] {
        guard isInCombinedGroup(activeDashboardID) else { return [] }
        var merged: [SessionSummary] = []
        // An id another dashboard already gave keeps the first one's row, so
        // the list never holds one id twice.
        var taken = listed
        for dashboard in savedDashboardRegistry.dashboards where dashboard.id != activeDashboardID {
            guard isInCombinedGroup(dashboard.id), let chats = combinedDashboardChats[dashboard.id] else { continue }
            // That dashboard's Pulse chat, as its feed names it or as it last
            // named it there, stays behind its Pulse, as this one's does.
            let key = dashboard.id.uuidString
            let feed = combinedDashboardPulse[dashboard.id]
            let home = feed?.homeChatID.map { ($0, feed?.profile) }
                ?? pulseRememberedHomes[key].map { ($0, pulseRememberedProfiles[key]) }
            let hidden = guestPrivateSessions[dashboard.id] ?? []
            // Its bots' workstreams stay with their bot, as this one's do
            // (isWorkstreamRow): Hermes lists a resolved one.
            let workstreams = knownWorkstreams(on: dashboard.id)
            let fresh = chats.sessions.filter { row in
                guard !taken.contains(row.id), !GuestsClient.isPrivate(row, in: hidden),
                      !BotWorkStore.isWorkstream(row, among: workstreams) else { return false }
                guard let home, profilesMatch(row.profile ?? "", home.1 ?? row.profile ?? "") else { return true }
                return !row.nestingIDs.contains(home.0)
            }
            taken.formUnion(fresh.map(\.id))
            merged = V2FilterSelection.mergedByRecency(merged, fresh)
        }
        return merged
    }

    /// The other combined dashboards' chats the Chats list shows: only in
    /// All, since one profile's list holds that profile's chats alone (Eric,
    /// 2026-11-16). Grouped by profile, each dashboard's get a section of
    /// their own.
    func chatListCombinedChats(excluding listed: Set<String>) -> [SessionSummary] {
        isAllProfilesChatsOn ? otherCombinedDashboardsChats(excluding: listed) : []
    }

    /// The dashboard another combined dashboard's row came from; nil for
    /// the dashboard on screen's own rows.
    func combinedChatDashboard(_ session: SessionSummary) -> UUID? {
        guard let id = session.combinedDashboardID, id != activeDashboardID else { return nil }
        return id
    }

    /// The badge another combined dashboard's row carries.
    func combinedChatBadge(_ session: SessionSummary) -> V2DashboardBadge? {
        guard let id = combinedChatDashboard(session), let badge = combinedDashboardBadge(id) else { return nil }
        return V2DashboardBadge(letter: badge.letter, colorIndex: badge.colorIndex, name: badge.name)
    }

    /// A switch to another combined dashboard during a call it would end
    /// says to end the call first, as a notification from that dashboard
    /// does. A live call on the phone goes on across it, on its own
    /// dashboard (no-switch stage 2), so that switch goes ahead: only
    /// Classic voice, CarPlay, the Watch and a ringing call from Hermes
    /// still refuse.
    func refusesCombinedSwitchDuringCall(to dashboardID: UUID?) -> Bool {
        guard isCallEndingDashboardSwitch(to: dashboardID) else { return false }
        showCallRefusal(AppLocalization.string("End the call to open a chat in another workspace."))
        return true
    }

    /// Opens another combined dashboard's row: in place on its own runtime
    /// while it's kept connected, else the switch to its dashboard, then the
    /// chat in its own profile, as a notification from that dashboard opens.
    func openCombinedChat(_ session: SessionSummary, in dashboardID: UUID) {
        // Kept connected: it opens in place, on that dashboard's own
        // runtime, with no switch (no-switch stage 2, AppState+FarChat.swift).
        if openFarChatInPlace(session, in: dashboardID) { return }
        // The notification path refuses during a call too; saying so here
        // keeps it to the tap.
        guard !refusesCombinedSwitchDuringCall(to: dashboardID) else {
            // Nothing opens: the chat the list closed over shows again now,
            // as another profile's row refused does.
            releaseChatListHold()
            return
        }
        PushNotificationService.shared.routeChatLink(combinedChatTarget(session, in: dashboardID))
    }

    /// Whether `openCombinedChat` can open this row in place, mirroring the
    /// open paths' own guards, so a row's hint says that instead of a switch.
    /// Drawn while the row shows, so it must not hand the socket on: the
    /// mutating handoff still runs only when the chat is opened.
    func opensCombinedChatInPlace(_ session: SessionSummary, in dashboardID: UUID) -> Bool {
        if isFarBotChat(session, in: dashboardID) {
            return farBotChatRuntime(in: dashboardID) != nil && farBot(for: session, in: dashboardID) != nil
        }
        return canHandOffKeptRuntime(in: dashboardID, on: session.profile ?? "default")
    }

    /// Whether `keptRuntime(_:on:)` would hand the kept socket to `profile`
    /// without changing anything now: the same connection and handoff guards,
    /// read only (desktop#1427 review).
    func canHandOffKeptRuntime(in dashboardID: UUID, on profile: String) -> Bool {
        guard dashboardID != dashboardIDOnScreen, isInCombinedGroup(dashboardID),
              let kept = keptDashboardRuntimes[dashboardID], kept.client.isConnected else { return false }
        guard (kept.client.profile ?? "default") != profile else { return true }
        guard !farCallStartHolds(dashboard: dashboardID),
              watchCallFarDashboardID != dashboardID else { return false }
        return kept.client.canHandOffSocket
    }

    /// Where another combined dashboard's row opens: its chat, in its own
    /// profile, on its dashboard.
    func combinedChatTarget(_ session: SessionSummary, in dashboardID: UUID) -> ConduitNotificationTarget {
        ConduitNotificationTarget(
            profile: session.profile ?? "default",
            sessionId: session.id,
            dashboardID: dashboardID,
            type: nil,
            isChatLink: true
        )
    }
}

/// One picture of Chats' profile strip in a combined group: a profile of
/// the dashboard on screen, or of another combined dashboard.
/// Another combined dashboard's profile Chats' strip narrows All to, in
/// place on that dashboard's kept connection (no switch).
struct ChatsFarProfileFocus: Equatable {
    let dashboardID: UUID
    let profile: String

    /// Its key in the strip's order, the chip it selects.
    var chipID: String { CombinedBotsHomeOrder.key(dashboardID, profile) }

    /// Whether a Chats row is one of its chats: that dashboard's, under
    /// any spelling of the profile.
    func lists(_ session: SessionSummary) -> Bool {
        session.combinedDashboardID == dashboardID
            && AppState.profilesMatch(session.profile ?? "", profile)
    }

    /// The same for a message match, by where it was found: its chat may be
    /// one the list hasn't loaded, or a workstream's, left to its bot.
    func lists(_ hit: SessionContentSearchHit) -> Bool {
        hit.dashboardID == dashboardID && AppState.profilesMatch(hit.profile ?? "", profile)
    }
}

extension AppState {
    /// The far profile Chats is narrowed to, while it still can be: All on,
    /// that dashboard not the one on screen and still kept, and its Hermes
    /// still listing the profile (one deleted or renamed there since leaves
    /// the strip, and so does the narrowing). Otherwise none, and the list
    /// is All again.
    var chatsFarProfileInEffect: ChatsFarProfileFocus? {
        guard let focus = chatsFarProfile, isAllProfilesChatsOn,
              focus.dashboardID != activeDashboardID,
              keptDashboardRuntimes[focus.dashboardID] != nil,
              farProfileStillListed(focus) else { return nil }
        return focus
    }

    /// A far profile Chats or Tasks shows that its Hermes no longer
    /// lists: each ends for good, so the profile made again later under
    /// the same name doesn't bring it back untapped.
    func endFarFocusesNoLongerListed(on dashboardID: UUID) {
        if let focus = chatsFarProfile, focus.dashboardID == dashboardID, !farProfileStillListed(focus) {
            clearChatsFarProfile()
        }
        if let focus = tasksFarProfile, focus.dashboardID == dashboardID, !farProfileStillListed(focus) {
            clearTasksFarProfile()
        }
    }

    /// The far profile is one its dashboard's last read still lists (or
    /// none was read yet).
    func farProfileStillListed(_ focus: ChatsFarProfileFocus) -> Bool {
        guard let listed = combinedDashboardChats[focus.dashboardID]?.profiles, !listed.isEmpty else { return true }
        return listed.contains { profilesMatch($0, focus.profile) }
    }

    /// A tap on another combined dashboard's face on Chats' strip: All
    /// narrowed to that profile's chats there, read through its kept
    /// connection as All already reads them, with no switch (as the
    /// desktop's profile column does, desktop#319). False when that
    /// dashboard isn't kept connected: the tap switches there as before.
    @discardableResult
    func focusChatsOnFarProfile(_ profile: String, in dashboardID: UUID) -> Bool {
        guard dashboardID != activeDashboardID,
              let runtime = runtime(for: dashboardID), runtime.isConnected else { return false }
        if !isAllProfilesChatsOn { setAllProfilesChatsOn(true) }
        chatsFarProfile = ChatsFarProfileFocus(dashboardID: dashboardID, profile: profile)
        return true
    }

    func clearChatsFarProfile() {
        if chatsFarProfile != nil { chatsFarProfile = nil }
    }

    /// Projects lists the dashboard on screen's projects alone, a project
    /// opening through its connection: Chats narrowed to a far profile
    /// switches to that dashboard and profile as Projects shows, so the
    /// list is the selected face's rather than the dashboard left under
    /// it. False when no narrowing is in effect, or the switch didn't
    /// land on it (another pick, All or a switch replaced it meanwhile, or
    /// `stillShowsProjects` says Projects was left before it committed:
    /// the narrowing then stays, for Sessions). During any call (one that
    /// would go on across the switch included) nothing switches and
    /// nothing is said: Projects keeps listing the dashboard
    /// on screen's, as it did before, since showing it opens no chat.
    @discardableResult
    func switchToFarProfileForProjects(stillShowsProjects: @escaping () -> Bool = { true }) async -> Bool {
        guard let focus = chatsFarProfileInEffect,
              !isVoiceCallInProgress else { return false }
        return await switchForCombinedProfile(
            in: focus.dashboardID,
            profile: focus.profile,
            quietDuringCall: true,
            stillWanted: { [weak self] in self?.chatsFarProfile == focus && stillShowsProjects() }
        )
    }

    /// Chats' New Chat while the list is narrowed to a far profile: the
    /// chat is made there and opened in place (`startFarNewChat`). One
    /// whose kept connection can't take it now switches there and starts
    /// it as New Chat does on that dashboard.
    func startNewChatInFarProfile(_ focus: ChatsFarProfileFocus) {
        // One at a time, as New Chat (`canTapNewChat` dims it meanwhile).
        guard !isStartingNewChat else { return }
        isStartingNewChat = true
        // A chat opened meanwhile is the newer choice: the chat made isn't
        // opened over it, nor a switch made for it.
        let navigation = chatNavigationGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let stillWanted = { [weak self] () -> Bool in
                guard let self else { return false }
                return self.chatsFarProfileInEffect == focus && self.chatNavigationGeneration == navigation
            }
            let outcome = await self.startFarNewChat(profile: focus.profile, in: focus.dashboardID, stillWanted: stillWanted)
            self.isStartingNewChat = false
            switch outcome {
            case .started:
                return
            case .failed(let said):
                if let said { self.showChatOpenFailure(said) }
            case .notInPlace:
                guard stillWanted(),
                      // Still this narrowing (All or another face tapped
                      // meanwhile ends it), or already on that dashboard,
                      // switched to by hand while the chat was being made.
                      await self.switchForCombinedProfile(in: focus.dashboardID, profile: focus.profile, stillWanted: { [weak self] in
                          guard let self, self.chatNavigationGeneration == navigation else { return false }
                          return self.chatsFarProfile == focus || self.activeDashboardID == focus.dashboardID
                      }) else { return }
                self.startNewChat()
            }
        }
    }
}

struct CombinedProfileChip: Identifiable, Equatable {
    /// The dashboard whose profile it is; nil only outside a group.
    let dashboardID: UUID?
    let profile: String
    /// Another dashboard's: a tap switches there.
    let isOther: Bool

    /// Its key in the group's one order (Bots Home's): a profile and its
    /// bot are the same thing in Hermes.
    var id: String { CombinedBotsHomeOrder.key(dashboardID, profile) }
}

extension AppState {
    /// Chats' profile strip in a combined group: every dashboard's profiles
    /// in one row, in the order the person set on Bots Home (Eric,
    /// 2026-11-16: "a row of portraits on top like one dashboard"). Until
    /// arranged, each dashboard's in Saved Dashboards order, this one's
    /// (`own`) in its own order. Outside a group, or with no other
    /// dashboard's profiles known yet, just `own`.
    func combinedProfileStrip(own: [String]) -> [CombinedProfileChip] {
        let mine = own.map { CombinedProfileChip(dashboardID: activeDashboardID, profile: $0, isOther: false) }
        guard isInCombinedGroup(activeDashboardID) else { return mine }
        var chips: [CombinedProfileChip] = []
        var others = false
        var mineListed = false
        for dashboard in savedDashboardRegistry.dashboards {
            if dashboard.id == activeDashboardID {
                chips += mine
                mineListed = true
            } else if isInCombinedGroup(dashboard.id), let profiles = otherCombinedDashboardProfiles(dashboard.id) {
                chips += profiles.map { CombinedProfileChip(dashboardID: dashboard.id, profile: $0, isOther: true) }
                others = true
            }
        }
        guard others else { return mine }
        if !mineListed { chips = mine + chips }
        // One Hermes saved at two addresses: its profile shows once, as
        // Bots Home shows its bot, at the place its copies were saved at.
        // This dashboard's copy is always the one kept. Which dashboards are
        // one Hermes comes from what their lists share, a chat, a wait or a
        // Bot Chat, so a Hermes running no bots is found too (issue 2741).
        let (kept, twins) = Self.oneChipPerHermes(chips, hermes: combinedHermesGroups, onScreen: activeDashboardID)
        chips = kept
        let saved = CombinedBotsHomeOrder.handingOn(combinedBotsHomeOrder, twins: twins)
        return CombinedBotsHomeOrder.ordered(chips, saved: saved, key: \.id)
    }

    /// Each dashboard of the group to its Hermes' number, from what the
    /// lists share (`combinedHermesEvidence`) and the rosters' Bot Chats.
    var combinedHermesGroups: [UUID?: Int] { combinedHermesGroups(byRecordsOnly: false) }

    /// `byRecordsOnly`: from what the lists share alone, leaving out the
    /// Hermes id each plugin reports of itself, for what one host's word
    /// shouldn't decide for another's (a Pulse approval's phone change,
    /// CodeRabbit on #4844).
    func combinedHermesGroups(byRecordsOnly: Bool) -> [UUID?: Int] {
        // As the screen sees the group, whatever scope asks (issue 3210).
        guard actingOnRuntimeOnScreen else {
            return act(onRuntime: runtimeOnScreen) { combinedHermesGroups(byRecordsOnly: byRecordsOnly) }
        }
        var evidence = combinedHermesEvidence
        if byRecordsOnly {
            evidence = evidence.mapValues { $0.filter { !$0.hasPrefix(Self.hermesIDEvidencePrefix) } }
        }
        for bot in shownBotRoster where isInCombinedGroup(activeDashboardID) {
            if let id = bot.canonicalSession?.id { evidence[activeDashboardID, default: []].insert(id) }
        }
        // Each kept dashboard's bots as last read, the grid's sections or
        // not: with the screen outside the group the grid shows none, and
        // two kept dashboards sharing only a Bot Chat are still one Hermes.
        for dashboard in savedDashboardRegistry.dashboards where dashboard.id != activeDashboardID && isInCombinedGroup(dashboard.id) {
            for bot in combinedDashboardBots[dashboard.id]?.bots ?? [] {
                if let id = bot.canonicalSession?.id { evidence[dashboard.id, default: []].insert(id) }
            }
        }
        return Self.oneHermesGroups(evidence)
    }

    /// The other dashboards of the group that are the same Hermes as `id`:
    /// an answer given on one leaves each one's Needs you.
    func combinedHermesTwins(of id: UUID?, byRecordsOnly: Bool = false) -> Set<UUID> {
        let hermes = combinedHermesGroups(byRecordsOnly: byRecordsOnly)
        guard let group = hermes[id] else { return [] }
        return Set(hermes.compactMap { other, otherGroup in
            other.flatMap { $0 != id && otherGroup == group ? $0 : nil }
        })
    }

    /// One chip per profile per Hermes: the dashboard on screen's copy,
    /// else the first in `chips`' order. `twins`: each kept chip's key to
    /// the keys of the copies left out, which take its place in the order.
    static func oneChipPerHermes(
        _ chips: [CombinedProfileChip],
        hermes: [UUID?: Int],
        onScreen: UUID?
    ) -> (kept: [CombinedProfileChip], twins: [String: [String]]) {
        func oneHermes(_ a: UUID?, _ b: UUID?) -> Bool {
            a == b || (hermes[a] != nil && hermes[a] == hermes[b])
        }
        var kept: [CombinedProfileChip] = []
        var dropped = Set<String>()
        var twins: [String: [String]] = [:]
        let first = chips.filter { $0.dashboardID == onScreen }
        for chip in first + chips.filter({ $0.dashboardID != onScreen }) {
            let name = chip.profile.lowercased()
            if let twin = kept.first(where: { $0.dashboardID != chip.dashboardID && $0.profile.lowercased() == name && oneHermes($0.dashboardID, chip.dashboardID) }) {
                dropped.insert(chip.id)
                twins[twin.id, default: []].append(chip.id)
            } else {
                kept.append(chip)
            }
        }
        return (dropped.isEmpty ? chips : chips.filter { !dropped.contains($0.id) }, twins)
    }

    /// Another combined dashboard's profiles as last read: with its chats,
    /// else with its waits. They stand through a dropped connection, as its
    /// chats do.
    func otherCombinedDashboardProfiles(_ id: UUID) -> [String]? {
        let profiles = combinedDashboardChats[id]?.profiles ?? keptDashboardProfiles[id]?.profiles
        return profiles.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A strip pick of another combined dashboard's profile: the switch
    /// there through its kept connection, the strip staying as it was (the
    /// group's one order), its list no longer All. True once it's on screen;
    /// the caller then picks the profile as the strip does on one dashboard.
    ///
    /// A profile its Hermes no longer has (deleted or renamed there since
    /// the strip's last read) switches nothing and leaves the strip; one
    /// the switch's own profile list doesn't name leaves its All as it was
    /// (issue 2646).
    ///
    /// `endingTheCall`: the caller already ended its own conversation for
    /// the switch (CarPlay's agent list, whose idle voice screen counts as
    /// a call), so nothing is refused over it. `quietDuringCall`: a switch
    /// nobody tapped for (Projects shown over a far narrowing) doesn't
    /// happen under any call, one that would go on across it included,
    /// and stops without the alert when a call starts meanwhile.
    func switchForCombinedProfile(
        in dashboardID: UUID,
        profile: String? = nil,
        endingTheCall: Bool = false,
        quietDuringCall: Bool = false,
        stillWanted: @escaping () -> Bool = { true }
    ) async -> Bool {
        guard endingTheCall || !refusesCombinedSwitchDuringCall(to: dashboardID) else { return false }
        if let profile {
            guard await combinedProfileStillListed(profile, in: dashboardID) else { return false }
            // A launch a newer one replaced while the list was read
            // neither switches nor ends a call.
            guard stillWanted() else { return false }
            // A call may have started while the list was read. A switch
            // nobody tapped for (`quietDuringCall`: Projects shown) just
            // doesn't happen, with no alert about opening a chat.
            if quietDuringCall, !endingTheCall, isVoiceCallInProgress { return false }
            guard endingTheCall || !refusesCombinedSwitchDuringCall(to: dashboardID) else { return false }
            // The switch resumes on the picked profile, not first on the
            // one it last used there (Eric, 2026-11-16). A quiet switch
            // writes it only as it commits, so one that doesn't leaves the
            // dashboard's remembered profile as it was.
            if !quietDuringCall { rememberActiveProfile(profile, for: dashboardID) }
        }
        // Asked again as the switch commits, after its hop: a launch a newer
        // one replaced in that window doesn't switch (issue 3088). A quiet
        // one also stops for a call that opened in that window.
        let commits: () -> Bool
        if quietDuringCall {
            commits = { [weak self] in
                guard let self, stillWanted(), endingTheCall || !self.isVoiceCallInProgress else { return false }
                if let profile { self.rememberActiveProfile(profile, for: dashboardID) }
                return true
            }
        } else {
            commits = stillWanted
        }
        await switchDashboard(to: dashboardID, stillWanted: commits)
        guard activeDashboardID == dashboardID else { return false }
        // Its own list has the last word: the profile list read moves off a
        // profile it doesn't name, and its All stays as it was.
        if let profile, !profiles.isEmpty, !profiles.contains(where: { profilesMatch($0, profile) }) { return false }
        setAllProfilesChatsOn(false)
        return true
    }

    /// Whether another combined dashboard's Hermes still has a profile its
    /// strip chip shows, asked anew through its kept connection at the tap.
    /// One it no longer lists leaves the strip, its chats leave All and its
    /// waits leave Needs you at once (issue 2646). With no kept connection,
    /// or no list to be had, nothing speaks against the chip.
    func combinedProfileStillListed(_ profile: String, in dashboardID: UUID) async -> Bool {
        guard let runtime = keptDashboardRuntimes[dashboardID],
              let listed = await keptDashboardProfileNames(dashboardID, runtime, fresh: true) else { return true }
        guard !listed.contains(where: { profilesMatch($0, profile) }) else { return true }
        // Let go, opened or out of the group while the read was out: the
        // chip is gone with it.
        guard keptDashboardRuntimes[dashboardID]?.bridge === runtime.bridge, activeDashboardID != dashboardID else {
            return false
        }
        if let chats = combinedDashboardChats[dashboardID] {
            // Seeded now, so a pass that read the old list before this
            // can't bring the chip back. Every profile the list no longer
            // has goes, not just the tapped one, so a later publish can't
            // rebuild another deleted profile's workspace (issue 3034).
            func stillListed(_ name: String) -> Bool { listed.contains { profilesMatch($0, name) } }
            combinedDashboardChats[dashboardID] = CombinedDashboardChats(
                bridge: chats.bridge,
                profiles: chats.profiles.filter(stillListed),
                sessions: chats.sessions.filter { stillListed($0.profile ?? "") },
                at: chats.at,
                seededAt: Date(),
                cronIDs: chats.cronIDs,
                cronAt: chats.cronAt,
                unreadProfiles: chats.unreadProfiles.filter(stillListed)
            )
            // A Chats or Tasks narrowing to a profile that's gone ends here
            // too, not only at the next read pass.
            endFarFocusesNoLongerListed(on: dashboardID)
        }
        needsYou.forgetOther(dashboardID, profilesOtherThan: Set(listed))
        retainWidgetProfiles(Set(listed), dashboardID: dashboardID)
        // A visit there before the deletion left it remembered: the next
        // switch there resumes on one it lists, not on the deleted one.
        if let remembered = rememberedActiveProfile(for: dashboardID),
           !listed.contains(where: { profilesMatch($0, remembered) }) {
            forgetActiveProfile(for: dashboardID)
        }
        return false
    }
}

extension AppState {
    /// A dashboard's kept chats narrowed to the profiles its Hermes lists
    /// now: the rows and unread marks of the rest go, `unread` joins the
    /// marks, and it's read anew on the next pass (issue 3034, #3117
    /// review). Stamped as seeded `at` the pass that narrowed it, so a pass
    /// started before it can't bring the old list back. Pure, for tests.
    static func combinedChats(_ last: CombinedDashboardChats, keepingProfiles listed: [String],
                              unread: Set<String>, at now: Date) -> CombinedDashboardChats {
        var kept = CombinedDashboardChats(
            bridge: last.bridge,
            profiles: listed,
            sessions: last.sessions.filter { row in listed.contains { profilesMatch(row.profile ?? "default", $0) } },
            at: .distantPast,
            seededAt: max(last.seededAt ?? now, now),
            cronIDs: last.cronIDs,
            cronAt: last.cronAt
        )
        kept.unreadProfiles = last.unreadProfiles.union(unread).filter { profile in listed.contains(profile) }
        return kept
    }

    /// Shows a far row's pin flag on its list (and on its kept runtime's
    /// sessions so an open far chat's title menu agrees), stamped so a list
    /// read started before it can't put the old one back (desktop#1427).
    @discardableResult
    func keepFarRowPinned(_ row: SessionSummary, profile: String, in far: UUID, pinned: Bool) -> Bool? {
        if let kept = keptDashboardRuntimes[far] {
            var updated = false
            for idx in kept.runtime.sessions.indices where kept.runtime.sessions[idx].id == row.id && Self.profilesMatch(kept.runtime.sessions[idx].profile ?? "default", profile) {
                kept.runtime.sessions[idx].isPinned = pinned
                updated = true
            }
            if updated, farChatDashboardID == far {
                objectWillChange.send()
            }
        }
        guard let chats = combinedDashboardChats[far],
              let index = chats.sessions.firstIndex(where: {
                  $0.id == row.id && Self.profilesMatch($0.profile ?? "default", profile)
              }) else { return nil }
        var sessions = chats.sessions
        let before = sessions[index].isPinned == true
        sessions[index].isPinned = pinned
        combinedDashboardChats[far] = CombinedDashboardChats(
            bridge: chats.bridge,
            profiles: chats.profiles,
            sessions: sessions,
            at: chats.at,
            seededAt: Date(),
            cronIDs: chats.cronIDs,
            cronAt: chats.cronAt,
            unreadProfiles: chats.unreadProfiles
        )
        return before
    }
}
