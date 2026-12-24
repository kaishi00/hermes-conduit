//
//  AppState+StudioRoomChat.swift
//  Conduit
//
//  A bot's film chat ("<Film> · Studio") shown in Studio's Room itself
//  (Eric 2026-12-19: "display the chat in this tab instead of a link to the
//  chat? Going back and forth sucks"). The desktop's Room docks the chat as
//  its own chat page; here the Room follows it as the Work panel follows a
//  workstream (AppState+WorkBeside.swift): resumed, kept with no reply
//  running, and drawn by the pane's own view with the chat's composer
//  (V2BesideChatPane). The chat lives under its bot's profile, so the Room
//  switches to that profile first, as a tap on the chat's link did; Studio
//  stays where it is. Open Chat takes it to Conduit's chats, with its cards
//  and approvals, as the link did before.
//
//  While the switch and the resume run, the Room draws the chat's saved
//  copy, as a chat opened in Conduit's chats shows its copy before Hermes
//  answers, and the copy it follows is saved as it opens and as it's left.
//  It's kept while the film's page is open, so coming back to the Room
//  from another place shows it at once (Eric 2026-12-24: "still pretty
//  laggy").
//

import Foundation

/// The film chat Studio's Room shows, by the ids its chat answers to.
struct StudioRoomChat: Equatable {
    var ids: Set<String>
    /// The film chat's own session, as the film names it.
    let session: String
    /// The bot's profile the chat lives under.
    let profile: String
    let title: String
    /// The dashboard Studio read the film from: the one on screen.
    let dashboardID: UUID
    /// Its chat is still being resumed (or its profile switched to): the
    /// Room says so.
    var isOpening: Bool
    /// How many rows its saved copy kept when the open read it (0 with
    /// none): a copy shorter than that (a compact resume's) never replaces
    /// it. Nil when the read hadn't answered, which saves nothing.
    var savedRows: Int?
    /// Each opening its own: leaving the Room, or another film's chat,
    /// before the first resume answers leaves that answer out.
    let openingID = UUID()
}

/// The Room's open under way: the film chat it's for, and that chat's saved
/// copy once it's read, which the Room draws until Hermes sends the chat.
struct StudioRoomOpening {
    let request: UUID
    let session: String
    /// The bot's profile the chat lives under, as the open spells it.
    var profile: String
    let dashboardID: UUID
    /// Drawn only: not followed, it takes no message and no tap.
    var saved: BackgroundChat?
    /// How many rows the saved copy kept, once read (0 with none).
    var savedRows: Int?
}

/// The Room's open as a task of its own (`showStudioRoomChat`).
struct StudioRoomOpenTask {
    let session: String
    /// The profile as the film named it.
    let profile: String?
    let dashboardID: UUID?
    /// Its own: a page that left before the task began (which ends it) leaves it nothing to open.
    var token = UUID()
    let task: Task<String?, Never>
}

extension AppState {
    /// The followed chat the Room draws; nil while it opens, or with none.
    var studioRoomChat: BackgroundChat? {
        guard let studioRoom, !studioRoom.isOpening else { return nil }
        return backgroundChats.first {
            $0.dashboardID == studioRoom.dashboardID && $0.profile == studioRoom.profile
                && !$0.sessionIDs.isDisjoint(with: studioRoom.ids)
        }
    }

    /// Whether `ids` on `(dashboardID, profile)` is the Room's film chat.
    func isStudioRoomChat(dashboardID: UUID?, profile: String, answering ids: Set<String>) -> Bool {
        guard let studioRoom, !studioRoom.ids.isDisjoint(with: ids) else { return false }
        return dashboardID == studioRoom.dashboardID && profile == studioRoom.profile
    }

    /// The Room's open under way for `session`, when one is.
    func studioRoomOpening(for session: String) -> StudioRoomOpening? {
        guard let opening = studioRoomOpening, opening.request == studioRoomRequest,
              opening.session == session else { return nil }
        return opening
    }

    /// The Room's open of `session`, run as a task of its own: the Room
    /// going to another place doesn't cancel it, and the Room coming back
    /// waits on the same one, with its answer. `owner` is the film page
    /// whose leaving closes the chat.
    func showStudioRoomChat(session: String, profile: String?, title: String, dashboardID: UUID?, owner: UUID) async -> String? {
        if let running = studioRoomOpenTask, running.session == session, running.profile == profile,
           running.dashboardID == dashboardID {
            studioRoomOwners.insert(owner)
            return await running.task.value
        }
        // Who holds the chat is decided here, before the task begins, and
        // the task changes none of it: this page with the others when the
        // chat is the one shown or opening and no other open waits to replace
        // it, else this page alone. So a leave before the task begins ends it.
        if studioRoomOpenTask == nil,
           studioRoom.map({ $0.session == session && $0.dashboardID == dashboardID }) == true
            || studioRoomOpening(for: session)?.dashboardID == dashboardID {
            studioRoomOwners.insert(owner)
        } else {
            studioRoomOwners = [owner]
        }
        let token = UUID()
        let task = Task { [weak self] () -> String? in
            guard let self, self.studioRoomOpenTask?.token == token else { return nil }
            return await self.openStudioRoomChat(session: session, profile: profile, title: title,
                                                 dashboardID: dashboardID)
        }
        studioRoomOpenTask = StudioRoomOpenTask(session: session, profile: profile, dashboardID: dashboardID,
                                                token: token, task: task)
        let answer = await task.value
        if studioRoomOpenTask?.task == task { studioRoomOpenTask = nil }
        return answer
    }

    /// Shows the film chat `session` of `profile` in the Room: switches to
    /// the bot's profile when another is in use (refused while that would
    /// end a call), then resumes the chat and follows it. Returns what to
    /// say when it can't, nil once it shows (or the Room moved on). `owner`,
    /// when given, is the page that holds it; `showStudioRoomChat` has
    /// settled that before and gives none.
    @discardableResult
    func openStudioRoomChat(session: String, profile named: String?, title: String, dashboardID: UUID?,
                            owner: UUID? = nil) async -> String? {
        let gone = AppLocalization.string("That chat is no longer available.")
        guard !session.isEmpty, let dashboardID, dashboardID == dashboardIDOnScreen else { return gone }
        // A blank profile names none: the chat is the profile in use's, as its link opened it.
        var profile = notificationProfileID(named) ?? activeProfile
        if let shown = studioRoom, shown.session == session, shown.profile == profile,
           shown.dashboardID == dashboardID {
            if let owner { studioRoomOwners.insert(owner) }
            return nil
        }
        // The Room came back while its open still runs: that one carries on,
        // and the Room draws it from there.
        if let under = studioRoomOpening(for: session), under.dashboardID == dashboardID, under.profile == profile {
            if let owner { studioRoomOwners.insert(owner) }
            return nil
        }
        replaceStudioRoomChat()
        // This open's own, so one the Room left (or replaced) while the
        // switch or the resume ran shows nothing.
        let request = UUID()
        studioRoomRequest = request
        if let owner { studioRoomOwners = [owner] }
        studioRoomOpening = StudioRoomOpening(request: request, session: session, profile: profile, dashboardID: dashboardID)
        showSavedStudioRoomCopy(session: session, profile: profile, title: title, dashboardID: dashboardID, request: request)
        func fail(_ words: String) -> String? {
            guard studioRoomRequest == request else { return nil }
            studioRoomRequest = nil
            studioRoom = nil
            studioRoomOpening = nil
            besideChatLive.forget(keeping: backgroundChats)
            return words
        }
        let offline = AppLocalization.string(
            "Conduit isn't connected to Hermes right now. It reconnects on its own, so try again in a moment."
        )
        // A switch already under way (the agent picked before this one)
        // ends first, so this open's own switch isn't refused by it.
        if isProfileSwitching {
            await waitOutProfileSwitchSlideIn()
            guard studioRoomRequest == request else { return nil }
        }
        if runtimeOnScreen.activeProfile != profile {
            // A live call that goes on across the switch (all-live stage 2) doesn't refuse.
            let refusal = AppLocalization.string("End the call to open a chat in another profile.")
            guard !isCallEndingProfileSwitch else { return fail(refusal) }
            if profile != "default", !profiles.contains(profile) {
                // The saved list can predate a new profile (or a first
                // pairing): read it once before saying the chat is gone,
                // as its link does. A list that can't be read says nothing.
                let read = await readProfiles()
                guard studioRoomRequest == request else { return nil }
                guard dashboardIDOnScreen == dashboardID else { return fail(gone) }
                guard read else { return fail(offline) }
                // The list read can spell it as the host does (ATLAS, atlas).
                if let listed = notificationProfileID(named) {
                    profile = listed
                    studioRoomOpening?.profile = listed
                }
                guard profile == "default" || profiles.contains(profile) else { return fail(gone) }
            }
            // The switch closes the chats kept on show, the outgoing
            // profile's: this one is set once it's done.
            await switchProfile(to: profile, reusing: nil, refusingCallsWith: refusal)
            guard studioRoomRequest == request else { return nil }
            guard dashboardIDOnScreen == dashboardID, runtimeOnScreen.activeProfile == profile else {
                return fail(AppLocalization.string("Couldn't open that chat. Try again."))
            }
        }
        guard isConnected else { return fail(offline) }
        let opening = StudioRoomChat(ids: [session], session: session, profile: profile, title: title,
                                     dashboardID: dashboardID, isOpening: true)
        // Already followed (a reply of its own still running when it was
        // left): the copy is shown as it is.
        if let followed = backgroundChats.first(where: {
            $0.dashboardID == dashboardID && $0.profile == profile && $0.answers(to: session)
        }) {
            var shown = opening
            shown.ids = followed.sessionIDs
            shown.isOpening = false
            shown.savedRows = studioRoomOpening?.savedRows
            studioRoom = shown
            studioRoomOpening = nil
            besideChatLive.moved(keeping: backgroundChats)
            // Saved as it opens, as one Hermes sends (a reply still running saves as it ends).
            saveStudioRoomCopy()
            return nil
        }
        studioRoom = opening
        do {
            try await resumeAndFollow(
                session,
                title: title,
                dashboardID: dashboardID,
                profile: profile,
                botProfile: profile,
                on: runtimeOnScreen,
                stillWanted: { [weak self] in self?.studioRoomRequest == request && self?.studioRoom == opening }
            ) { [weak self] ids in
                var shown = opening
                shown.ids = ids
                shown.isOpening = false
                shown.savedRows = self?.studioRoomOpening?.savedRows
                self?.studioRoom = shown
                self?.studioRoomOpening = nil
            }
        } catch {
            return fail(AppLocalization.string("Couldn't open that chat. Try again."))
        }
        // A switch or a close while it resumed took it: the Room says it isn't shown.
        guard studioRoomRequest == request, studioRoomChat != nil else {
            return fail(AppLocalization.string("Couldn't open that chat. Try again."))
        }
        // Hermes' rows become its saved copy, which the next open draws at once.
        saveStudioRoomCopy()
        return nil
    }

    /// Reads the chat's saved copy for the open `request`, which the Room
    /// draws until Hermes sends the chat. One that answers after Hermes did
    /// sets the floor of the chat shown, and saves it.
    func showSavedStudioRoomCopy(session: String, profile: String, title: String, dashboardID: UUID, request: UUID) {
        let wipes = savedChatWipeCount(of: dashboardID)
        offlineChatCache.readTranscript(session, dashboardID: dashboardID, profile: profile) { [weak self] saved in
            // A wipe since the read began answers nothing: no copy, and no
            // floor that would save one back.
            guard let self, self.studioRoomRequest == request,
                  self.savedChatWipeCount(of: dashboardID) == wipes else { return }
            let rows = saved?.messages.count ?? 0
            guard var opening = self.studioRoomOpening, opening.request == request else {
                if let shown = self.studioRoom, shown.session == session, shown.dashboardID == dashboardID,
                   !shown.isOpening, shown.savedRows == nil {
                    self.studioRoom?.savedRows = rows
                    self.saveStudioRoomCopy()
                }
                return
            }
            opening.savedRows = rows
            guard let saved, !saved.messages.isEmpty else {
                self.studioRoomOpening = opening
                return
            }
            let state = ChatState()
            state.messages = saved.messages.map(\.chatMessage)
            opening.saved = BackgroundChat(
                sessionIDs: [session, saved.sessionID],
                durableSessionID: saved.sessionID,
                title: title,
                dashboardID: dashboardID,
                profile: profile,
                isBotChat: false,
                state: state
            )
            self.studioRoomOpening = opening
        }
    }

    /// The Room's chat with no reply running becomes its saved copy (one
    /// still running is saved as its turn ends, as any followed chat's).
    /// A copy holding fewer rows than the saved one (a long chat's compact
    /// resume) leaves it be.
    func saveStudioRoomCopy() {
        guard let chat = studioRoomChat, let floor = studioRoom?.savedRows,
              !chat.isRunning, !predatesNewChatRun(chat),
              OfflineChatCacheStore.keptRows(of: chat.rows).count >= floor else { return }
        saveBackgroundChatCopy(chat)
    }

    /// The film's page went (back to the films, another tab, Studio closed)
    /// or another agent's chat opens: its chat is let go unless a reply
    /// still runs in it, as any chat left mid-reply, and an open still under
    /// way shows nothing.
    func closeStudioRoomChat() {
        replaceStudioRoomChat()
        studioRoomOpenTask = nil
        studioRoomOwners = []
        besideChatLive.forget(keeping: backgroundChats)
    }

    /// What a new open replaces: the chat shown, and an open under way,
    /// which then shows nothing.
    private func replaceStudioRoomChat() {
        studioRoomRequest = nil
        studioRoomOpening = nil
        letGoOfStudioRoomChat()
    }

    /// The film page `owner` went (or its Room shows another kind of
    /// agent): its Room's chat goes once no other page's Room shows it, and
    /// one another page's Room opened since stays.
    func closeStudioRoomChat(ownedBy owner: UUID) {
        guard studioRoomOwners.remove(owner) != nil, studioRoomOwners.isEmpty else { return }
        closeStudioRoomChat()
    }

    /// A profile or dashboard switch (`closeKeptChats`), or the Room
    /// leaving: the chat it showed is let go unless a reply still runs, or
    /// the pane, the Work panel or a window still shows the same copy (the
    /// Room adopts one already followed). An open under way carries on, as
    /// the Room's own switch is one.
    func letGoOfStudioRoomChat() {
        guard let shown = studioRoom else { return }
        // As it was left, for the next open to draw at once.
        saveStudioRoomCopy()
        studioRoom = nil
        guard !isKeptChat(dashboardID: shown.dashboardID, profile: shown.profile, answering: shown.ids) else { return }
        letGoOfIdleFollowedChat(answering: shown.ids, dashboardID: shown.dashboardID, profile: shown.profile)
    }

    /// Open Chat: the film chat in Conduit's chats, with its cards,
    /// approvals and the full composer, as the Room's link opened it before.
    /// Studio closes for it where it covers the app
    /// (`studioOpensChatGeneration`).
    func openStudioFilmChatInChats(session: String, profile: String?, dashboardID: UUID?) {
        closeStudioRoomChat()
        studioOpensChatGeneration &+= 1
        openAppLink(.session(id: session, profile: profile, dashboard: dashboardID?.uuidString))
    }

    /// The Room's chat in Conduit's chats, for the call its composer starts,
    /// or the one its open is for while its saved copy is drawn.
    func openStudioRoomChatInChats() {
        if let shown = studioRoom {
            openStudioFilmChatInChats(session: shown.session, profile: shown.profile, dashboardID: shown.dashboardID)
        } else if let opening = studioRoomOpening, opening.request == studioRoomRequest {
            openStudioFilmChatInChats(session: opening.session, profile: opening.profile, dashboardID: opening.dashboardID)
        }
    }

    /// Delete Saved Chats, or a dashboard's saved chats wiped
    /// (`dashboardID`, every one's when nil): the saved copy the Room draws
    /// while it opens goes with them, and its chat saves no copy again
    /// until it opens anew.
    func forgetStudioRoomSavedCopy(dashboardID: UUID?) {
        if var opening = studioRoomOpening, dashboardID == nil || opening.dashboardID == dashboardID {
            opening.saved = nil
            opening.savedRows = nil
            studioRoomOpening = opening
        }
        if let shown = studioRoom, dashboardID == nil || shown.dashboardID == dashboardID {
            studioRoom?.savedRows = nil
        }
    }
}
