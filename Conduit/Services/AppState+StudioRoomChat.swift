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
    /// Each opening its own: leaving the Room, or another film's chat,
    /// before the first resume answers leaves that answer out.
    let openingID = UUID()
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

    /// Shows the film chat `session` of `profile` in the Room: switches to
    /// the bot's profile when another is in use (refused while that would
    /// end a call), then resumes the chat and follows it. Returns what to
    /// say when it can't, nil once it shows (or the Room moved on).
    @discardableResult
    func openStudioRoomChat(session: String, profile named: String?, title: String, dashboardID: UUID?) async -> String? {
        let gone = AppLocalization.string("That chat is no longer available.")
        guard !session.isEmpty, let dashboardID, dashboardID == dashboardIDOnScreen else { return gone }
        // A blank profile names none: the chat is the profile in use's, as its link opened it.
        var profile = notificationProfileID(named) ?? activeProfile
        if let shown = studioRoom, shown.session == session, shown.profile == profile,
           shown.dashboardID == dashboardID { return nil }
        closeStudioRoomChat()
        // This open's own, so one the Room left (or replaced) while the
        // switch or the resume ran shows nothing.
        let request = UUID()
        studioRoomRequest = request
        func fail(_ words: String) -> String? {
            guard studioRoomRequest == request else { return nil }
            studioRoomRequest = nil
            studioRoom = nil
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
                if let listed = notificationProfileID(named) { profile = listed }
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
            studioRoom = shown
            besideChatLive.moved(keeping: backgroundChats)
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
                self?.studioRoom = shown
            }
        } catch {
            return fail(AppLocalization.string("Couldn't open that chat. Try again."))
        }
        // A switch or a close while it resumed took it: the Room says it isn't shown.
        guard studioRoomRequest == request, studioRoomChat != nil else {
            return fail(AppLocalization.string("Couldn't open that chat. Try again."))
        }
        return nil
    }

    /// The Room went (another agent, another tab, Studio closed): its chat
    /// is let go unless a reply still runs in it, as any chat left
    /// mid-reply, and an open still under way shows nothing.
    func closeStudioRoomChat() {
        studioRoomRequest = nil
        letGoOfStudioRoomChat()
    }

    /// A profile or dashboard switch (`closeKeptChats`), or the Room
    /// leaving: the chat it showed is let go unless a reply still runs, or
    /// the pane, the Work panel or a window still shows the same copy (the
    /// Room adopts one already followed). An open under way carries on, as
    /// the Room's own switch is one.
    func letGoOfStudioRoomChat() {
        guard let shown = studioRoom else { return }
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

    /// The Room's chat in Conduit's chats, for the call its composer starts.
    func openStudioRoomChatInChats() {
        guard let shown = studioRoom else { return }
        openStudioFilmChatInChats(session: shown.session, profile: shown.profile, dashboardID: shown.dashboardID)
    }
}
