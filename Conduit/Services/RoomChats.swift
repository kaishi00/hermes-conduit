//
//  RoomChats.swift
//  Conduit
//
//  A room's private chat with one of your agents (designs/cross-owner-agents,
//  C5b). Group Info's "Ask … about this room" opens a chat with that agent,
//  in its own profile, and tells your Hermes which room it's about
//  (`PUT /rooms/chats`, notifier 0.117): each turn there is told the room,
//  and the agent reads it with its room tool. Nothing written there goes to
//  the room. Wrap Up opens the same chat and asks for notes; an agent that
//  only listens in a room leaves its notes there on its own once the room
//  goes quiet (room_chats.py). One chat per room and profile, the latest
//  kept.
//

import Foundation

/// A room's chat, as your Hermes keeps it for one profile.
struct RoomChat: Equatable {
    let roomID: String
    let chatID: String
    /// The last seq of the room its notes cover.
    let notesSeq: Int
}

/// The plugin's room chats routes, per profile.
struct RoomChatsClient {
    static let capability = "room-chats"
    static let path = "/api/plugins/conduit_push/rooms/chats"

    typealias Request = RoomLinksClient.Request

    /// The dashboard the requests go to (nil in tests).
    var dashboardID: UUID?
    let request: Request

    init(dashboardID: UUID? = nil, request: @escaping Request) {
        self.dashboardID = dashboardID
        self.request = request
    }

    /// `profile`'s room chats.
    func chats(profile: String) async throws -> [RoomChat] {
        let response = try await request(DashboardPath.withProfile(Self.path, profile: profile), "GET", nil, nil)
        guard response["ok"] as? Bool == true, let chats = response["chats"] as? [[String: Any]] else {
            throw HermesError.invalidResponse
        }
        return chats.compactMap(Self.chat)
    }

    /// `chatID` is `profile`'s chat about the room from now on.
    func open(roomID: String, chatID: String, profile: String) async throws -> RoomChat {
        let response = try await request(DashboardPath.withProfile(Self.path, profile: profile), "PUT",
                                         ["room_id": roomID, "chat_id": chatID], nil)
        guard response["ok"] as? Bool == true, let object = response["chat"] as? [String: Any],
              let chat = Self.chat(object) else { throw HermesError.invalidResponse }
        return chat
    }

    static func chat(_ object: [String: Any]) -> RoomChat? {
        guard let roomID = object["room_id"] as? String, !roomID.isEmpty,
              let chatID = object["chat_id"] as? String, !chatID.isEmpty else { return nil }
        return RoomChat(roomID: roomID, chatID: chatID, notesSeq: object["notes_seq"] as? Int ?? 0)
    }
}

/// One of your agents in the open room, which Group Info offers a chat with.
struct RoomChatAgent: Equatable {
    let profile: String
    let name: String

    /// Your agents still in a room with other people's agents; none in a
    /// room of your own agents only, which has nothing of other people's to
    /// ask about.
    static func agents(in members: [GroupMember]) -> [RoomChatAgent] {
        guard members.contains(where: \.isPeer) else { return [] }
        var agents: [RoomChatAgent] = []
        for member in members where !member.isPeer && member.out == nil {
            guard let profile = member.profile, !profile.isEmpty,
                  !agents.contains(where: { AppState.profilesMatch($0.profile, profile) }) else { continue }
            agents.append(RoomChatAgent(profile: profile, name: GroupRoomTurns.displayName(of: member)))
        }
        return agents
    }
}

/// How opening a room's chat went.
enum RoomChatOpenOutcome: Equatable {
    case opened
    /// Another navigation took the screen meanwhile.
    case superseded
    /// Hermes doesn't have the chat (deleted there, or never written to
    /// and pruned).
    case gone
    /// Hermes said it doesn't have the chat, in the words it also uses
    /// while it hands a chat over (`not_found`): whether it's gone is asked.
    case notFound
    /// It may open on another try (a dropped connection, a timeout).
    case failed
}

/// Opens a room's chat: the one your Hermes keeps for the room and profile,
/// else a new one it's told about first, so the chat's first turn already
/// knows its room. Its steps are the app's, passed in.
struct RoomChatOpener {
    /// The profile's room chats.
    var chats: (_ profile: String) async throws -> [RoomChat]
    /// A new chat in the profile: the id it runs under, and the id Hermes
    /// keeps it by (none from a Hermes that didn't say). Until it's titled
    /// or written to it's Hermes' lazy row, which Hermes prunes.
    var create: (_ profile: String) async throws -> (runtimeID: String, storedID: String?)
    /// The chat, by the id Hermes keeps it by, is the room's.
    var register: (_ roomID: String, _ chatID: String, _ profile: String) async throws -> RoomChat
    /// Titles the chat by the id it runs under, which writes its row, so
    /// it can be opened by the id Hermes keeps it by.
    var title: (_ runtimeID: String, _ profile: String, _ title: String) async throws -> Void
    /// Opens the chat on screen.
    var open: (_ chatID: String, _ profile: String, _ title: String) async -> RoomChatOpenOutcome
    /// Whether Hermes' own record says the chat is gone, asked when the
    /// open's refusal may pass. False when it can't be read.
    var isGone: (_ chatID: String, _ profile: String) async -> Bool
    /// Sends a message in the chat, while it's the one on screen.
    var send: (_ chatID: String, _ text: String) async -> Bool
    /// Whether a title write was refused for a title the profile already
    /// has: Hermes keeps titles unique per profile, so two rooms of one
    /// name, or a replaced chat that's still there, take the next number.
    var titleTaken: (Error) -> Bool = BotChatTitleCollision.isError

    /// Tries for a free title before giving up.
    static let titleTries = 5

    /// A chat the plugin keeps that Hermes no longer has is replaced by a
    /// new one; one that didn't open for another reason stays the room's.
    /// Throws when the chats can't be read or the new one can't be made,
    /// registered or titled: a chat is never made while the room's own may still be
    /// there. A new chat Hermes gave no stored id for is never registered
    /// or opened: its runtime id names nothing once the chat closes.
    @MainActor
    func run(roomID: String, roomName: String, profile: String, wrapUp: Bool) async throws -> RoomChatOpenOutcome {
        let title = RoomChatText.chatTitle(roomName)
        let kept = try await chats(profile).first { $0.roomID == roomID }
        var outcome = RoomChatOpenOutcome.gone
        if let kept {
            outcome = await open(kept.chatID, profile, title)
            // Still there, or no telling: it stays the room's.
            if outcome == .notFound { outcome = await isGone(kept.chatID, profile) ? .gone : .failed }
        }
        if outcome == .gone {
            // Titled only once registered: one your Hermes refused stays a lazy row Hermes prunes, never a
            // stray chat that doesn't know its room.
            let created = try await create(profile)
            guard let chatID = created.storedID, !chatID.isEmpty else { throw HermesError.invalidResponse }
            _ = try await register(roomID, chatID, profile)
            // Untitled, it's a lazy row its stored id doesn't open yet: the next try finds it gone and
            // replaces it, as a Bot Chat whose title didn't land isn't opened either.
            let taken = try await freeTitle(created.runtimeID, profile: profile, title: title)
            outcome = await open(chatID, profile, taken)
            // Just registered as the room's: not found yet is only not open yet.
            if outcome == .notFound { outcome = .failed }
            if outcome == .opened, wrapUp {
                _ = await send(chatID, RoomChatText.wrapUpPrompt)
            }
            return outcome
        }
        if outcome == .opened, wrapUp, let kept {
            _ = await send(kept.chatID, RoomChatText.wrapUpPrompt)
        }
        return outcome
    }

    /// Titles the new chat `title`, else "`title` (2)" and on while the
    /// profile has the title already: the title it took.
    @MainActor
    private func freeTitle(_ runtimeID: String, profile: String, title: String) async throws -> String {
        for number in 1...Self.titleTries {
            let candidate = number == 1 ? title : "\(title) (\(number))"
            do {
                try await self.title(runtimeID, profile, candidate)
                return candidate
            } catch {
                guard number < Self.titleTries, titleTaken(error) else { throw error }
            }
        }
        throw HermesError.invalidResponse
    }
}

/// What Group Info says about a room's chats.
enum RoomChatText {
    static var sectionTitle: String { AppLocalization.string("Ask Your Agent", table: .rooms) }

    static func ask(_ name: String) -> String {
        AppLocalization.string("Ask \(name) about this room", table: .rooms)
    }

    static func wrapUp(_ name: String) -> String {
        AppLocalization.string("Wrap Up with \(name)", table: .rooms)
    }

    static var footer: String {
        AppLocalization.string("Opens a private chat with your agent about this room. Nothing you write there goes to the room. An agent that only listens leaves you notes there when the room goes quiet.", table: .rooms)
    }

    /// The message Wrap Up sends in the room's chat.
    static var wrapUpPrompt: String {
        AppLocalization.string("Wrap up this room for me: what was decided, what I said I'd do, what I might have missed, and anything waiting on my answer.", table: .rooms)
    }

    static func chatTitle(_ roomName: String) -> String {
        let name = roomName.trimmingCharacters(in: .whitespacesAndNewlines)
        return AppLocalization.string("About \(name.isEmpty ? AppLocalization.string("a room") : name)", table: .rooms)
    }

    static var failureTitle: String { AppLocalization.string("Could not open the room's chat", table: .rooms) }

    /// The banner's words, once Group Info has closed.
    static func failure(_ reason: String) -> String {
        AppLocalization.string("Could not open the room's chat: \(reason)", table: .rooms)
    }

    static var wrapUpBlockedByDraft: String {
        AppLocalization.string("Wrap Up wasn't sent: this chat has a draft. Send or clear it, then try again.", table: .rooms)
    }

    static var openFailure: String { AppLocalization.string("The chat didn't open. Try again.", table: .rooms) }
}

extension AppState {
    /// Whether the host's plugin keeps rooms' chats. Not in
    /// `usedCapabilities`, as with Links.
    var canOpenRoomChats: Bool {
        notifierPlugin.reports(RoomChatsClient.capability)
    }

    /// Your agents in the open room Group Info offers a chat with. Another
    /// combined dashboard's room, open in place, offers its own: by that
    /// dashboard's plugin and bots, their chats opening in place there.
    var activeRoomChatAgents: [RoomChatAgent] {
        guard activeRoomSurface != nil else { return [] }
        if let runtime = roomRuntimeToEnter { return act(onRuntime: runtime) { activeRoomChatAgents } }
        guard canOpenRoomChats else { return [] }
        return RoomChatAgent.agents(in: GroupRoomTurns.members(activeRoomMembers, namedBy: botRoster))
    }

    /// Requests stay with the dashboard they were made for.
    var roomChatsClient: RoomChatsClient {
        let dashboard = activeDashboardID
        return RoomChatsClient(dashboardID: dashboard) { [weak self] path, method, body, timeout in
            guard let self, self.activeDashboardID == dashboard else { throw DashboardTicketBridgeError.notReady }
            return try await self.roomRouteJSON(path: path, method: method, body: body, timeoutMilliseconds: timeout)
        }
    }

    /// Whether the dashboard in use has no record of a room's chat: Hermes
    /// answers 404 about the session itself. Any other answer, a proxy's
    /// 404 too, says nothing about it.
    func roomChatIsGone(_ chatID: String, profile: String) async -> Bool {
        let id = chatID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? chatID
        do {
            _ = try await roomRouteJSON(
                path: DashboardPath.withExplicitProfile("/api/sessions/\(id)", profile: profile),
                method: "GET", body: nil, timeoutMilliseconds: nil
            )
            return false
        } catch DashboardTicketBridgeError.http(status: 404, detail: let detail) {
            return detail.localizedCaseInsensitiveContains("session")
        } catch {
            return false
        }
    }

    /// Opens the open room's chat with `agent`, and with `wrapUp` asks it for
    /// notes there. Nil when it opened (or another navigation took over),
    /// else why not, for Group Info to say while it's still `shown` on its
    /// room; once it has closed, or its room has (for the chat, or for
    /// another room), the app's banner says it instead.
    func openRoomChat(with agent: RoomChatAgent, wrapUp: Bool, shown: () -> Bool = { true }) async -> String? {
        let room = activeRoomSurface.map { $0.copy?.id ?? $0.room.roomID }
        guard let failure = await openRoomChatFailure(with: agent, wrapUp: wrapUp) else { return nil }
        if shown(), activeRoomSurface.map({ $0.copy?.id ?? $0.room.roomID }) == room { return failure }
        errorMessage = RoomChatText.failure(failure)
        return nil
    }

    private func openRoomChatFailure(with agent: RoomChatAgent, wrapUp: Bool) async -> String? {
        // Another combined dashboard's room: its chat is read, made and
        // registered on its own dashboard, across the steps' awaits.
        if let runtime = roomRuntimeToEnter {
            return await actAcrossAwaits(onRuntime: runtime) { await openRoomChatFailure(with: agent, wrapUp: wrapUp) }
        }
        guard canOpenRoomChats, isConnected, client != nil, let surface = activeRoomSurface else {
            return RoomLinksClient.message(for: HermesError.notConnected)
        }
        // A far room's chat opens in place on its dashboard, in its
        // agent's profile there, with no switch.
        let far = farRoomRuntime == nil ? nil : surface.dashboardID
        // The room as it stands now: left since (closed, or another room or a chat
        // opened), its far chat doesn't open over what's there.
        // Its own first open closes the room, so that one step of the epoch
        // is taken after it for the open of the chat that replaces a gone one.
        // With the room closed by that first open, the epoch no longer
        // moves: the chat viewport's generation, taken at the re-take, then
        // says whether a chat or the list was opened since, while the
        // replacement was made, registered or titled (issue 3252).
        final class RoomEpoch { var value = 0; var viewport: UInt64? }
        let roomEpoch = RoomEpoch()
        roomEpoch.value = groupRoomEpoch
        // Another profile's chat opens after a switch to it, which would end the call.
        if far == nil, !profilesMatch(agent.profile, activeProfile), isCallEndingProfileSwitch {
            return AppLocalization.string("End the call to open a chat in another profile.")
        }
        let roomID = surface.room.roomID
        let routes = roomChatsClient
        // Every step on the dashboard it started on: after a switch, the rest stops.
        let dashboardID = activeDashboardID
        // A new chat and its title go through the client in use when they're made, scoped by the profile in
        // use then: a kept chat in another profile is opened after a switch to it, which replaces the client.
        let opener = RoomChatOpener(
            chats: { profile in try await routes.chats(profile: profile) },
            create: { [weak self] profile in
                guard let self, self.activeDashboardID == dashboardID, let client = self.client else { throw HermesError.notConnected }
                let scoped = self.profilesMatch(profile, self.activeProfile) ? nil : profile
                let created = try await self.createRoomChatSession(using: client, profile: scoped)
                if let returned = created.profile, !self.profilesMatch(returned, profile) {
                    throw HermesError.invalidResponse
                }
                return (created.sessionId, created.storedSessionId)
            },
            register: { roomID, chatID, profile in
                try await routes.open(roomID: roomID, chatID: chatID, profile: profile)
            },
            title: { [weak self] runtimeID, profile, title in
                guard let self, self.activeDashboardID == dashboardID, let client = self.client else { throw HermesError.notConnected }
                // To the id it runs under, as a Bot Chat's title goes.
                try await self.titleRoomChatSession(runtimeID, title: title, using: client,
                                                     profile: self.profilesMatch(profile, self.activeProfile) ? nil : profile)
            },
            open: { [weak self] chatID, profile, title in
                guard let self, self.activeDashboardID == dashboardID else { return .failed }
                if let far {
                    guard self.groupRoomEpoch == roomEpoch.value,
                          roomEpoch.viewport.map({ $0 == self.chatViewportTransitionGeneration }) ?? true else { return .superseded }
                    // From the screen's own scope, as a chat link of that
                    // dashboard opens: the open enters its runtime itself.
                    let outcome = await self.actAcrossAwaits(onRuntime: self.runtimeOnScreen) {
                        await self.openFarRoomChat(chatID, profile: profile, in: far)
                    }
                    // Only the open's own close of the room is taken: a room
                    // opened meanwhile keeps the screen from the replacement.
                    if self.groupRoomEpoch == roomEpoch.value &+ 1, self.activeRoomSurface == nil {
                        roomEpoch.value = self.groupRoomEpoch
                        roomEpoch.viewport = self.chatViewportTransitionGeneration
                    }
                    return outcome
                }
                return await self.openRoomChatSession(chatID, profile: profile, title: title)
            },
            isGone: { [weak self] chatID, profile in
                guard let self, self.activeDashboardID == dashboardID else { return false }
                return await self.roomChatIsGone(chatID, profile: profile)
            },
            send: { [weak self] chatID, text in
                guard let self, self.activeDashboardID == dashboardID else { return false }
                // Only into the room's chat: another chat opened meanwhile gets nothing.
                guard let active = self.activeSessionId,
                      active == chatID || self.chatOwnSessionIDs(for: active).contains(chatID) else { return false }
                // A chat still settling on screen, or with a turn running, takes it into its composer, to
                // send: Wrap Up never steers, queues or interrupts by the busy setting.
                let shown = self.errorMessage
                if await self.submitComposer(text: text, onBusy: {}) { return true }
                // Another chat opened while it failed: its composer isn't the room's.
                guard self.activeSessionId == active else { return false }
                // Never over a draft the chat already has: the banner says Wrap Up wasn't sent, unless a send
                // that failed has said why.
                if self.composerDraftStore.hasDraft(for: self.composerDraftKeyOnScreen) {
                    if self.errorMessage == shown { self.errorMessage = RoomChatText.wrapUpBlockedByDraft }
                } else {
                    self.prefillComposer(text)
                }
                return false
            }
        )
        do {
            let outcome = try await opener.run(roomID: roomID, roomName: surface.room.name, profile: agent.profile,
                                               wrapUp: wrapUp)
            return outcome == .opened || outcome == .superseded ? nil : RoomChatText.openFailure
        } catch {
            return RoomLinksClient.message(for: error)
        }
    }
}
