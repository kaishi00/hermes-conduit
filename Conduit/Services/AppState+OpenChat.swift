//
//  AppState+OpenChat.swift
//  Conduit
//
//  Opening a chat: a widget's or a bot's Bot Chat, a room's chat, a saved
//  session, a notification's target, and the profile a conversation
//  belongs to. Moved out of AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - Opening chats

    func openWidgetConversation(
        _ reference: WidgetConversationReference,
        workspace: WidgetWorkspaceID,
        lease: WidgetLaunchLease
    ) async -> WidgetLaunchOutcome {
        guard lease.isCurrent, activeDashboardID == workspace.dashboardID,
              activeProfile == workspace.profile, let client, isConnected else { return .deferred }
        if reference.kind == .dashboard {
            guard reference.scopeProfile == workspace.profile,
                  activeProfileSessions.contains(where: { $0.id == reference.sessionID
                    || $0.alternateIds.contains(reference.sessionID)
                    || $0.storedSessionId == reference.sessionID }) else {
                return .failed(AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
            }
            let transition = beginExplicitChatViewportTransition(ownedBy: lease)
            guard lease.isCurrent else {
                finishChatViewportTransition(generation: transition)
                return .deferred
            }
            let outcome = await performSessionOpen(
                reference.sessionID,
                reusing: transition,
                widgetLease: lease
            )
            guard lease.isCurrent else {
                finishChatViewportTransition(generation: transition)
                return .deferred
            }
            if outcome != .opened { finishChatViewportTransition(generation: transition) }
            return outcome == .opened ? .handled : .failed(AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
        }

        // A kept bot opens as its Bots list row does: Hermes' lookup below
        // confirms the chat.
        guard let botName = reference.botName,
              botName == reference.scopeProfile,
              let bot = shownBotRoster.first(where: { $0.name == botName && !$0.isHiddenByMeta }) else {
            return .failed(AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
        }
        do {
            let rows: [BotChatLookupRow]
            if let lookup = chatResumeLifecycleOperations.findBotChat {
                rows = try await lookup(client, bot.name)
            } else {
                rows = try await client.findBotChatSession(profile: bot.name)
            }
            guard lease.isCurrent, self.client === client else { return .deferred }
            guard case .success(.openExisting(let registryID, let resumeID)) = BotChatResolver.resolve(
                rows: rows,
                rosterCanonicalID: bot.canonicalSessionID
            ), registryID == reference.sessionID || resumeID == reference.sessionID else {
                return .failed(AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
            }
            let transition = beginExplicitChatViewportTransition(ownedBy: lease)
            guard lease.isCurrent else {
                finishChatViewportTransition(generation: transition)
                return .deferred
            }
            noteBotChatOpen([resumeID, registryID], bot: bot)
            let outcome = await performSessionOpen(
                resumeID,
                reusing: transition,
                conversationProfile: bot.name,
                preferredTitle: bot.displayLabel,
                widgetLease: lease
            )
            guard lease.isCurrent else {
                finishChatViewportTransition(generation: transition)
                return .deferred
            }
            if outcome != .opened { finishChatViewportTransition(generation: transition) }
            return outcome == .opened ? .handled : .failed(AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
        } catch {
            return lease.isCurrent
                ? .failed(AppLocalization.string("WidgetLaunch.ConversationUnavailable"))
                : .deferred
        }
    }

    func openWidgetVoice(workspace: WidgetWorkspaceID, lease: WidgetLaunchLease) async -> WidgetLaunchOutcome {
        guard lease.isCurrent,
              activeDashboardID == workspace.dashboardID,
              activeProfile == workspace.profile else { return .deferred }
        guard !isVoiceCallInProgress else {
            return .failed(AppLocalization.string("End the call before starting another voice conversation."))
        }
        let authorization = lease.initialCaptureAuthorization()
        let intent = PendingVoiceIntent(profile: workspace.profile, startsFreshConversation: true, source: .newCall)
        let opened = await openVoiceConversation(intent, widgetLease: lease, initialCaptureAuthorization: authorization)
        guard lease.isCurrent || authorization.mayStartCapture else { return .deferred }
        return opened ? .handled : .deferred
    }

    /// Opens a bot's canonical Bot Chat: consult the name-identity registry,
    /// open the confirmed chat (lineage tip), or — only once absence is
    /// CONFIRMED — create the one hidden "Bot Chat". Fail-closed throughout:
    /// any other failed lookup, or an empty answer the roster still
    /// contradicts, NEVER mints a chat, because that is the one remaining
    /// way to fork a bot's forever chat; a lookup the host itself answers
    /// `not_found` ("session not found") is confirmed absence and creates
    /// it. Concurrent opens
    /// of the same bot share one flight. `presentationMigrationSessionIDs`
    /// are the ids a notification recorded its decision card under; the
    /// open (existing, created or adopted chat) promotes that card into the
    /// chat (a flight already running for the bot keeps its own).
    /// `viewportTransitionGeneration` is the transition a notification open
    /// already began: the chat open reuses it, so a newer tap that began its
    /// own supersedes this open before it selects the chat.
    @discardableResult
    func openBotChat(
        for bot: BotProfile,
        presentationMigrationSessionIDs: Set<String> = [],
        viewportTransitionGeneration: UInt64? = nil
    ) async -> Bool {
        await openBotChatOutcome(
            for: bot,
            presentationMigrationSessionIDs: presentationMigrationSessionIDs,
            viewportTransitionGeneration: viewportTransitionGeneration
        ) == .opened
    }

    /// How a Bot Chat's open ended: `.failed` only when it didn't open and
    /// nothing newer took over, so the chat on screen is still the one open
    /// before this open began.
    enum BotChatOpenOutcome: Equatable {
        case opened, superseded, failed
        /// `SessionOpenOutcome.restoreFailed`.
        case restoreFailed
    }

    /// How long a list's tap waits for a connection being made.
    static let listOpenConnectionWait: Duration = .seconds(15)

    /// The same for a bot whose Bot Chat has a saved copy to show meanwhile:
    /// long enough for an ordinary reconnect, so its cover doesn't stay up
    /// over rows the phone already has.
    static let keptBotChatConnectionWait: Duration = .seconds(3)

    /// Waits, up to `limit`, for a connection being made (a cold launch, a
    /// reconnect) to come up. True once connected; false at once when none
    /// is being made.
    func connectionComesUp(within limit: Duration) async -> Bool {
        if client != nil, isConnected { return true }
        guard isRecoveringConnection else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor [weak self] in
                guard let self else { return false }
                for await connected in self.isConnectedValues.values where connected { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// A Bot Chat that can't open while Hermes isn't connected says this;
    /// Bots Home takes it down once the connection is back.
    static var connectToChatWithBotsMessage: String {
        AppLocalization.string("Connect to Hermes to chat with bots.")
    }

    /// The key a Bot Chat's open flight is kept under: its bot's name, and
    /// on another combined dashboard's runtime (a far Bot Chat opening in
    /// place) that dashboard too, so a bot of the same name on two
    /// dashboards never joins the other's open.
    func botChatFlightKey(_ name: String) -> String {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard shownRuntime !== runtimeOnScreen, let dashboard = dashboardID(of: shownRuntime) else { return key }
        return "\(dashboard.uuidString)#\(key)"
    }

    /// `openBotChat`, saying whether a failed open was superseded. An open
    /// that brings no navigation of its own (a tap, a link, a new bot)
    /// begins one before Hermes' lookup, not after it: a newer tap then
    /// supersedes this open even while its lookup is out, so the bot tapped
    /// last is the one that opens, never the one whose lookup came back last.
    func openBotChatOutcome(
        for bot: BotProfile,
        presentationMigrationSessionIDs: Set<String> = [],
        viewportTransitionGeneration: UInt64? = nil
    ) async -> BotChatOpenOutcome {
        guard let client, isConnected else {
            errorMessage = Self.connectToChatWithBotsMessage
            return .failed
        }
        let flightKey = botChatFlightKey(bot.name)
        // A flight whose navigation a newer one took over will stand down:
        // a tap on its bot now opens on its own.
        if let flight = botChatOpenFlights[flightKey],
           viewportTransitionGeneration != nil || chatViewportTransitionIsCurrent(flight.transition) {
            let joined = await flight.task?.value ?? false
            // A notification that joined a flight its own newer transition
            // superseded would otherwise inherit that stand-down and do
            // nothing. While its transition is still current, it opens the
            // chat itself; the finished flight has left the map, so the
            // one-flight-per-bot fence still holds.
            guard !joined,
                  let viewportTransitionGeneration,
                  chatViewportTransitionIsCurrent(generation: viewportTransitionGeneration),
                  isConnected, client === self.client,
                  botChatOpenFlights[flightKey] == nil else {
                // A tap that joined: its chat opened, but a newer navigation
                // since then owns the screen, so the tap doesn't act on it.
                if joined {
                    return chatViewportTransitionIsCurrent(viewportTransitionGeneration ?? flight.transition)
                        ? .opened : .superseded
                }
                guard chatViewportTransitionIsCurrent(flight.transition) else { return .superseded }
                return botChatRestoreFailedTransition == flight.transition ? .restoreFailed : .failed
            }
        }
        let beganTransition = viewportTransitionGeneration == nil
        let epoch = botRosterEpoch
        let transition = viewportTransitionGeneration ?? beginExplicitChatViewportTransition()
        if beganTransition {
            botChatOnItsWay = BotChatOnItsWay(bot: bot.name, label: bot.displayLabel, transition: transition)
            noteChatScreenOpening(.botChat(bot.name), generation: transition)
        }
        // The closure captures the box WEAKLY: a strong capture would form
        // a flight<->task retain cycle that outlives the map entry.
        let flight = BotChatOpenFlight()
        flight.transition = transition
        let task = Task { @MainActor [weak self, weak flight] () -> Bool in
            // `flight` is retained strongly by the creating scope across
            // `await task.value`, so the weak capture only breaks the
            // box<->task cycle — it can never fire nil here.
            guard let self, let flight else { return false }
            // Identity-checked cleanup: a flight orphaned by a server switch
            // (map cleared, then a newer flight for the same bot) must never
            // evict that newer flight's entry.
            defer {
                if self.botChatOpenFlights[flightKey] === flight {
                    self.botChatOpenFlights.removeValue(forKey: flightKey)
                }
            }
            return await self.resolveAndOpenBotChat(
                bot,
                client: client,
                presentationMigrationSessionIDs: presentationMigrationSessionIDs,
                viewportTransitionGeneration: transition
            )
        }
        flight.task = task
        botChatOpenFlights[flightKey] = flight
        let opened = await task.value
        if botChatOnItsWay?.transition == transition { botChatOnItsWay = nil }
        // As a tap that joined: a navigation newer than this open, in the hop
        // back from its task, owns the screen, so the caller doesn't act on it
        // (Pulse's Do it would leave its words in that other chat).
        if opened { return chatViewportTransitionIsCurrent(generation: transition) ? .opened : .superseded }
        guard chatViewportTransitionIsCurrent(generation: transition) else { return .superseded }
        // Nothing replaced the chat on screen: its viewport goes on as it was.
        if beganTransition { finishChatViewportTransition(generation: transition) }
        // A server switch cancelled it: what it says is the outgoing
        // server's, never the next one's (issue 2085).
        guard botOpenFenceIsCurrent(epoch: epoch, client: client) else { return .superseded }
        return botChatRestoreFailedTransition == transition ? .restoreFailed : .failed
    }

    /// Opens `bot`'s Bot Chat for a list of bots (a Bots Home portrait or
    /// its overview's Chat, a Bots list row, a new bot, Bots Home's voice
    /// menu), which marked it with `beginOpeningBotChat` first; ends the
    /// mark. The shell pushed the chat's screen as the list closed, over the
    /// chat open before: an open that fails, while still the latest
    /// navigation, goes back to the list rather than leave another chat
    /// under this bot's tap. A restore that failed for now is this bot's
    /// own chat under its Retry, so the screen stays; it still isn't
    /// `.opened`.
    /// A tap made while Conduit is still connecting (a cold launch, a
    /// reconnect) waits for the connection, up to `connectionWait`, under
    /// the chat's cover, and then opens; it fails, with its notice, only
    /// once that wait is out. Failing at once popped the pushed screen back
    /// to the list on a cold launch's first tap (2026-11-18). A Bot Chat
    /// with a saved copy shows that instead of failing (Eric, 2026-12-23).
    @discardableResult
    func openBotChatFromList(_ bot: BotProfile, connectionWait: Duration = AppState.listOpenConnectionWait) async -> Bool {
        await openBotChatFromListOutcome(bot, connectionWait: connectionWait) == .opened
    }

    /// `openBotChatFromList` with its outcome, for a tap that keeps the
    /// screen on a chat whose restore failed for now.
    func openBotChatFromListOutcome(
        _ bot: BotProfile,
        connectionWait: Duration = AppState.listOpenConnectionWait
    ) async -> BotChatOpenOutcome {
        let writes = errorMessageWrites
        let epoch = botRosterEpoch
        let waited = !(client != nil && isConnected) && isRecoveringConnection
        let request = botChatOpenRequests
        let keepsCopy = waited && keptBotChatOpenID(of: bot) != nil
        _ = await connectionComesUp(within: keepsCopy ? min(connectionWait, Self.keptBotChatConnectionWait) : connectionWait)
        // While it waited, a newer tap or navigation took over, or the
        // list came back (Back): this tap stands down, saying nothing.
        let outcome: BotChatOpenOutcome
        if waited, epoch != botRosterEpoch || botChatLatestMark != bot.name || request != botChatOpenRequests
            || (showSidebar && botChatMarks[bot.name]?.pushed == true) {
            outcome = .superseded
        } else if !(client != nil && isConnected), await showKeptBotChat(of: bot) {
            outcome = .opened
        } else {
            outcome = await openBotChatOrShowItsCopy(bot)
        }
        // A server switch retired the list's marks with the rest of Bot
        // Mode's state: this open has no mark left to end, and a tap on the
        // next server's list may have made one under the same name.
        guard epoch == botRosterEpoch else { return outcome }
        let pushed = botChatMarks[bot.name]?.pushed ?? false
        // The list shows (it went back, or it never closed): the error
        // shows with a chat's composer, which isn't there, so the list
        // says it instead.
        if outcome == .failed, pushed || showSidebar {
            showSidebar = true
            // This open's own error, even when it reads like the one
            // already showing (a retry that failed the same way).
            if let error = errorMessage, errorMessageWrites != writes {
                botsListNotice = error
                errorMessage = nil
            } else {
                botsListNotice = AppLocalization.string("Could not open \(bot.displayLabel)'s Bot Chat.")
            }
        }
        endOpeningBotChat(bot.name)
        return outcome
    }

    /// Opens `bot`'s Bot Chat for a list's tap or a link, and shows its
    /// saved copy when Hermes couldn't be reached for it: the connection
    /// went while it opened, or no answer came to its lookup or its resume
    /// with the socket still up. A refusal is Hermes' answer, and fails.
    func openBotChatOrShowItsCopy(_ bot: BotProfile) async -> BotChatOpenOutcome {
        let writes = errorMessageWrites
        botChatLookupUnanswered = nil
        botChatOpenRefused = nil
        let opened = await openBotChatOutcome(for: bot)
        guard opened == .failed else { return opened }
        // Hermes' answer stands even when the connection went right after it.
        guard botChatOpenRefused.map({ profilesMatch($0, bot.name) }) != true else { return .failed }
        let copyStandsIn = copyWaitsForHermes && activeBotChatProfile.map { profilesMatch($0, bot.name) } == true
        guard !isConnected || copyStandsIn || botChatLookupUnanswered == bot.name else { return .failed }
        let reason = errorMessageWrites != writes ? errorMessage : nil
        guard await showKeptBotChat(of: bot) else { return .failed }
        if isConnected {
            // The banner says it's a copy; with the socket up, this says why.
            if errorMessage == nil, let reason { errorMessage = reason }
        } else if errorMessageWrites != writes {
            errorMessage = nil
        }
        return .opened
    }

    /// The id `bot`'s saved copy opens by while Hermes can't be asked for
    /// it: the canonical chat the roster names when the copy is of that one,
    /// else the copy's own stored id. Nil with no copy.
    func keptBotChatOpenID(of bot: BotProfile) -> String? {
        guard actingOnRuntimeOnScreen, let kept = keptBotChatCopy(of: bot.name) else { return nil }
        let openedAs = kept.transcript.sessionID
        return [bot.canonicalSession?.resolvedID, bot.canonicalSessionID, confirmedDurableSessionID(forRuntime: openedAs)]
            .compactMap { $0.flatMap(ChatScrollIdentityNormalization.sessionID) }
            .first(where: kept.sessionIDs.contains) ?? openedAs
    }

    /// Shows `bot`'s Bot Chat from the copy kept on the phone while Hermes
    /// can't be reached, as the chat on screen: the reconnect resumes it in
    /// place. False when there is nothing to show. The bot's own chat
    /// already on screen, with its rows or its copy, stays as it is.
    func showKeptBotChat(of bot: BotProfile) async -> Bool {
        if activeRoomSurface == nil, let open = activeBotChatProfile, profilesMatch(open, bot.name),
           !messages.isEmpty || copyWaitsForHermes {
            return true
        }
        guard let openID = keptBotChatOpenID(of: bot), let dashboardID = activeDashboardID else { return false }
        noteBotChatOpen([openID], bot: bot)
        savedBotChatOpens += 1
        defer { savedBotChatOpens -= 1 }
        _ = await performSessionOpenNotingRefusal(
            openID,
            reusing: nil,
            conversationProfile: bot.name,
            preferredTitle: bot.displayLabel,
            withoutHermes: true
        )
        guard activeSessionId == openID, copyWaitsForHermes else { return false }
        // Before this launch's first list there is no connection to resume
        // the chat on screen: the sync that brings the list opens it, as it
        // opens a chat picked in the saved list.
        if isShowingSavedChatList || connection == nil || client == nil {
            chatPickedFromSavedList = SavedChatListPick(
                dashboardID: dashboardID,
                profile: activeProfile,
                sessionIDs: offlineChatPresentation?.picked?.sessionIDs ?? [openID],
                openID: openID,
                rowID: openID
            )
        }
        return true
    }

    /// Bots Home opens a bot's Bot Chat (a portrait, its name, a lone bot's
    /// last reply): marked at once, so the shell pushes the chat's screen
    /// as the tap lands, and grown out of the portrait unless it opens
    /// beside the list (`zooms`). `opened` hears whether it opened.
    func openBotChatFromHome(
        _ bot: BotProfile,
        zooms: Bool,
        then opened: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        beginOpeningBotChat(bot.name, label: bot.displayLabel)
        if zooms { botZoom.tap(bot.name) }
        Task { @MainActor in
            let outcome = await openBotChatFromListOutcome(bot)
            if outcome != .opened, outcome != .restoreFailed, zooms { botZoom.openFailed(bot.name) }
            opened(outcome == .opened)
        }
    }

    /// Bots Home's field for a lone bot: its Bot Chat opens as a tap opens
    /// it and the words are sent there as the user's message, through the
    /// composer's own path (a running turn gets the profile's Steer or
    /// Queue). A send that doesn't go leaves them in that chat's composer.
    /// `handed` is false only when the chat didn't open, so the field
    /// keeps them.
    func askBotFromHome(
        _ bot: BotProfile,
        text: String,
        zooms: Bool,
        then handed: @escaping @MainActor (Bool) -> Void
    ) {
        openBotChatFromHome(bot, zooms: zooms) { [weak self] opened in
            guard let self, opened, self.activeBotChatProfile == bot.name else {
                // Its chat is up but not restored: the words wait in its
                // composer, unsent.
                if let self, self.openChatOpenFailureCanBeRetried, self.activeBotChatProfile == bot.name {
                    self.prefillComposer(text)
                    handed(true)
                    return
                }
                handed(false)
                return
            }
            Task { @MainActor in
                if await !self.submitComposer(text: text) {
                    // Into its composer only while it's still this bot's
                    // chat on screen; elsewhere the field keeps them.
                    guard self.activeBotChatProfile == bot.name else {
                        handed(false)
                        return
                    }
                    self.prefillComposer(text)
                }
                handed(true)
            }
        }
    }

    /// A bot open spans several awaited RPCs. Every step re-validates that
    /// the server identity this flight captured is still current; a server
    /// switch mid-flight (invalidation cancels the task AND bumps the epoch)
    /// abandons the flight silently — the user has moved on.
    func botOpenFenceIsCurrent(epoch: Int, client: HermesClient) -> Bool {
        epoch == botRosterEpoch && client === self.client
    }

    private func resolveAndOpenBotChat(
        _ bot: BotProfile,
        client: HermesClient,
        presentationMigrationSessionIDs: Set<String> = [],
        viewportTransitionGeneration: UInt64? = nil
    ) async -> Bool {
        let epoch = botRosterEpoch
        // THE identity lookup, on the bot's own profile. A failed RPC is not
        // "no Bot Chat exists" — it is "unknown", and unknown means retry —
        // except the host's own `not_found` ("session not found"), which is
        // confirmed absence and creates the one hidden chat below.
        var rows: [BotChatLookupRow] = []
        var lookupConfirmedMissing = false
        do {
            if let findBotChat = chatResumeLifecycleOperations.findBotChat {
                rows = try await findBotChat(client, bot.name)
            } else {
                rows = try await client.findBotChatSession(profile: bot.name)
            }
        } catch {
            guard botOpenFenceIsCurrent(epoch: epoch, client: client) else { return false }
            guard HermesClient.isSessionNotFoundError(error) else {
                return failBotChatOpen(bot, error: error, stage: .lookup, transition: viewportTransitionGeneration)
            }
            // The host itself answered the exact-title lookup `not_found`
            // ("session not found"): no Bot Chat is there to open, even for
            // a never-spoken bot whose roster pointer is stale. That clear
            // absence creates the one hidden chat below; timeouts, storage
            // refusals and every other failure still refuse to mint.
            lookupConfirmedMissing = true
        }
        // A newer navigation took over while the lookup was out (another
        // bot tapped): this open says nothing and makes nothing.
        guard botOpenFenceIsCurrent(epoch: epoch, client: client),
              chatViewportTransitionIsCurrent(viewportTransitionGeneration) else { return false }
        switch BotChatResolver.resolve(
            rows: rows,
            rosterCanonicalID: bot.canonicalSessionID,
            lookupConfirmedMissing: lookupConfirmedMissing
        ) {
        case .failure(.unconfirmedAbsence):
            refuseBotChatConfirmation(bot, transition: viewportTransitionGeneration)
            return false
        case .success(.openExisting(let registryID, let resumeID)):
            return await openCanonicalBotChat(
                bot,
                registryID: registryID,
                resumeID: resumeID,
                epoch: epoch,
                client: client,
                presentationMigrationSessionIDs: presentationMigrationSessionIDs,
                viewportTransitionGeneration: viewportTransitionGeneration
            )
        case .success(.create):
            return await createAndOpenBotChat(
                bot,
                client: client,
                epoch: epoch,
                presentationMigrationSessionIDs: presentationMigrationSessionIDs,
                viewportTransitionGeneration: viewportTransitionGeneration
            )
        }
    }

    /// Opens an existing canonical chat through the ordinary session
    /// machinery: `requestOpenSession`'s full path (identity capture,
    /// admission gate, hydration, reconcile). The resume rides the bot's
    /// profile scope; nothing bot-specific runs beside it.
    private func openCanonicalBotChat(
        _ bot: BotProfile,
        registryID: String,
        resumeID: String,
        epoch: Int,
        client: HermesClient,
        presentationMigrationSessionIDs: Set<String> = [],
        viewportTransitionGeneration: UInt64? = nil
    ) async -> Bool {
        let writes = errorMessageWrites
        noteBotChatOpen([resumeID, registryID], bot: bot)
        let outcome = await performSessionOpen(
            resumeID,
            reusing: viewportTransitionGeneration,
            presentationMigrationSessionIDs: presentationMigrationSessionIDs,
            conversationProfile: bot.name,
            preferredTitle: bot.displayLabel
        )
        // Only a GENUINE failure owned by this invocation may publish: a
        // superseded open (the user navigated elsewhere, or re-tapped this
        // same bot so a newer open owns the viewport) is navigation state,
        // not an error.
        // Nor is one whose saved copy stays up until Hermes can be reached.
        if outcome == .failed, !Task.isCancelled,
           botOpenFenceIsCurrent(epoch: epoch, client: client),
           !copyWaitsForHermes,
           // The open's own failure says more, even when its text matches
           // the error already showing (a retry that failed the same way);
           // an error from before it doesn't.
           errorMessage == nil || errorMessageWrites == writes {
            showChatOpenFailure(AppLocalization.string(
                "Could not open \(bot.displayLabel)'s Bot Chat."
            ), sessionIDs: [resumeID, registryID])
        }
        if outcome == .restoreFailed { botChatRestoreFailedTransition = viewportTransitionGeneration }
        return outcome == .opened
    }

    /// A room's new chat (RoomChats.swift), in `profile` (nil for the
    /// dashboard's).
    func createRoomChatSession(
        using client: HermesClient,
        profile: String?
    ) async throws -> ChatResumeLifecycleOperations.BranchResult {
        if let createRoomChat = chatResumeLifecycleOperations.createRoomChat {
            return try await createRoomChat(client, profile)
        }
        return try await client.createSession(inProfile: profile)
    }

    /// A room's new chat titled, by the id it runs under.
    func titleRoomChatSession(_ runtimeID: String, title: String, using client: HermesClient,
                              profile: String?) async throws {
        if let titleRoomChat = chatResumeLifecycleOperations.titleRoomChat {
            try await titleRoomChat(client, runtimeID, title, profile)
        } else {
            try await client.setSessionTitle(runtimeID, title: title, profile: profile)
        }
    }

    /// Opens a room's chat (RoomChats.swift) as an ordinary chat of
    /// `profile`: here, or in another profile than the dashboard's through
    /// a chat link's route, which switches to it first, as All's other
    /// profiles' chats open. Never as a Bot Chat, whose registry would
    /// route its pushes to the bot's own chat and hide it from its
    /// profile's list. A chat Hermes refused (gone, or another one) reads
    /// gone, and the restore error the refusal left is put back: the
    /// opener replaces the chat, once Hermes' record agrees when the refusal
    /// may pass (`notFound`).
    func openRoomChatSession(_ chatID: String, profile: String, title: String) async -> RoomChatOpenOutcome {
        let shownError = errorMessage
        guard !profilesMatch(profile, activeProfile) else {
            let result = await performSessionOpenNotingRefusal(
                chatID,
                reusing: nil,
                preferredTitle: title
            )
            switch result.outcome {
            case .opened: return .opened
            case .superseded: return .superseded
            case .restoreFailed: return .failed
            case .failed:
                guard result.refused else { return .failed }
                errorMessage = shownError
                return shownChat.reconciliationNotFoundMayPass ? .notFound : .gone
            }
        }
        let target = ConduitNotificationTarget(
            profile: profile, sessionId: chatID, dashboardID: activeDashboardID, type: nil, isChatLink: true
        )
        // The user's own open, not a tap's route: it records no attempt and
        // counts as the user's move, so a route waiting to retry another
        // chat stands down (issue 3610).
        let outcome = await openNotificationTargetOutcome(target, asRoute: false)
        // One attempt, never retried: a failure the route held back for a
        // retry is this open's last word.
        if outcome == .retry {
            // Hermes answered from the chat's own profile that it isn't
            // there: whether that passes is the opener's to ask.
            if shownChat.reconciliationNotFoundMayPass, profilesMatch(profile, activeProfile) {
                discardNotificationRouteFailure(for: target)
                errorMessage = shownError
                return .notFound
            }
            publishNotificationRouteFailure(for: target)
        }
        switch outcome {
        case .opened: return .opened
        case .failed:
            // Gone only once the route reached the chat's profile and Hermes refused it there: a dashboard
            // that couldn't be reached, or a call that started meanwhile, is no answer about the chat.
            guard !isCallEndingProfileSwitch, profilesMatch(profile, activeProfile) else { return .failed }
            errorMessage = shownError
            return .gone
        case .superseded: return .superseded
        case .retry, .unverified, .afterCall: return .failed
        }
    }

    /// Creates the bot's ONE forever chat (lookup confirmed absence): hidden,
    /// titled "Bot Chat", following the profile's current config. The eager
    /// `session.title` write materializes the lazy row BEFORE any open, so a
    /// second click can never mint a duplicate while the first is in flight.
    /// A title-uniqueness rejection — at the title write, or at `session.create`
    /// itself on gateways that enforce the canonical name at create time —
    /// means another writer won the canonical title in between:
    /// adopt-before-mint. Re-run the authoritative lookup and open the
    /// winner instead of forking. The in-memory registry is only seeded
    /// AFTER the canonical title has landed, so an abandoned lazy session
    /// never leaves a stale entry behind.
    private func createAndOpenBotChat(
        _ bot: BotProfile,
        client: HermesClient,
        epoch: Int,
        presentationMigrationSessionIDs: Set<String> = [],
        viewportTransitionGeneration: UInt64? = nil
    ) async -> Bool {
        let created: (sessionId: String, storedSessionId: String?)
        do {
            if let createBotChat = chatResumeLifecycleOperations.createBotChat {
                created = try await createBotChat(client, bot.name)
            } else {
                created = try await client.createBotChatSession(profile: bot.name)
            }
        } catch {
            if BotChatTitleCollision.isError(error) {
                return await adoptWinningBotChat(
                    bot,
                    client: client,
                    epoch: epoch,
                    presentationMigrationSessionIDs: presentationMigrationSessionIDs,
                    viewportTransitionGeneration: viewportTransitionGeneration
                )
            }
            guard botOpenFenceIsCurrent(epoch: epoch, client: client) else { return false }
            return failBotChatOpen(bot, error: error, stage: .create, transition: viewportTransitionGeneration)
        }
        guard botOpenFenceIsCurrent(epoch: epoch, client: client) else { return false }
        do {
            if let titleBotChat = chatResumeLifecycleOperations.titleBotChat {
                try await titleBotChat(client, created.sessionId, BotMode.canonicalChatTitle, bot.name)
            } else {
                try await client.setSessionTitle(
                    created.sessionId,
                    title: BotMode.canonicalChatTitle,
                    profile: bot.name
                )
            }
        } catch {
            if BotChatTitleCollision.isError(error) {
                return await adoptWinningBotChat(
                    bot,
                    client: client,
                    epoch: epoch,
                    presentationMigrationSessionIDs: presentationMigrationSessionIDs,
                    viewportTransitionGeneration: viewportTransitionGeneration
                )
            }
            guard botOpenFenceIsCurrent(epoch: epoch, client: client) else { return false }
            return failBotChatOpen(bot, error: error, stage: .title, transition: viewportTransitionGeneration)
        }
        guard botOpenFenceIsCurrent(epoch: epoch, client: client) else { return false }
        noteBotChatOpen([created.sessionId], bot: bot)
        // The open resumes the STORED id, as Desktop's does: Hermes finds a
        // chat by its stored key (the live session it just made, or the row
        // the title wrote) and answers 4007 for a runtime id. Opening the
        // runtime id failed the open, so a new bot's first message went to
        // a chat Conduit never had open, and it was gone on the way back.
        // A create that named no stored id is found by its title instead,
        // which just landed: the lookup gives the row to open.
        guard let storedID = created.storedSessionId else {
            return await adoptWinningBotChat(
                bot,
                client: client,
                epoch: epoch,
                presentationMigrationSessionIDs: presentationMigrationSessionIDs,
                viewportTransitionGeneration: viewportTransitionGeneration
            )
        }
        return await openCanonicalBotChat(
            bot,
            registryID: storedID,
            resumeID: storedID,
            epoch: epoch,
            client: client,
            presentationMigrationSessionIDs: presentationMigrationSessionIDs,
            viewportTransitionGeneration: viewportTransitionGeneration
        )
    }

    /// The canonical title was taken by another writer between our registry
    /// miss and the eager title. Re-consult the registry; adopt the winner.
    /// Our abandoned lazy session holds zero messages and the gateway prunes
    /// it. If the winner cannot be confirmed, fail closed — never open our
    /// untitled stray, never mint again. A create that named no stored id
    /// comes here too, after its own title landed: the winner is our chat.
    private func adoptWinningBotChat(
        _ bot: BotProfile,
        client: HermesClient,
        epoch: Int,
        presentationMigrationSessionIDs: Set<String> = [],
        viewportTransitionGeneration: UInt64? = nil
    ) async -> Bool {
        let rows: [BotChatLookupRow]
        do {
            if let findBotChat = chatResumeLifecycleOperations.findBotChat {
                rows = try await findBotChat(client, bot.name)
            } else {
                rows = try await client.findBotChatSession(profile: bot.name)
            }
        } catch {
            // A cancelled or server-switched flight abandons silently, like
            // every other stage; only a current flight speaks.
            guard botOpenFenceIsCurrent(epoch: epoch, client: client) else { return false }
            if chatViewportTransitionIsCurrent(viewportTransitionGeneration), showProfileMismatch(error, for: bot) { return false }
            refuseBotChatConfirmation(bot, error: error, transition: viewportTransitionGeneration)
            return false
        }
        guard botOpenFenceIsCurrent(epoch: epoch, client: client) else { return false }
        if case .success(.openExisting(let registryID, let resumeID)) =
            BotChatResolver.resolve(rows: rows, rosterCanonicalID: bot.canonicalSessionID) {
            return await openCanonicalBotChat(
                bot,
                registryID: registryID,
                resumeID: resumeID,
                epoch: epoch,
                client: client,
                presentationMigrationSessionIDs: presentationMigrationSessionIDs,
                viewportTransitionGeneration: viewportTransitionGeneration
            )
        }
        refuseBotChatConfirmation(bot, transition: viewportTransitionGeneration)
        return false
    }

    private enum BotChatOpenStage {
        case lookup
        case create
        case title
    }

    /// Publishes a failed open's reason, unless a newer navigation took
    /// over from `transition` (another bot tapped): that one owns the
    /// screen, and this open says nothing over it.
    private func failBotChatOpen(
        _ bot: BotProfile,
        error: Error,
        stage: BotChatOpenStage,
        transition: UInt64?
    ) -> Bool {
        if HermesClient.isMissingRPCMethod(error) {
            // True of the gateway whoever owns the screen.
            botModePhase = .gatewayUnsupported
            guard chatViewportTransitionIsCurrent(transition) else { return false }
            dropBotChatCopyHermesAnsweredFor(bot)
            errorMessage = AppLocalization.string("Update Hermes to use Bot Mode.")
        } else if !Task.isCancelled, chatViewportTransitionIsCurrent(transition) {
            if showProfileMismatch(error, for: bot) { return false }
            if !Self.couldNotReachHermes(error) { dropBotChatCopyHermesAnsweredFor(bot) }
            switch stage {
            case .lookup:
                if Self.couldNotReachHermes(error) { botChatLookupUnanswered = bot.name }
                showChatOpenFailure(AppLocalization.string(
                    "Could not check \(bot.displayLabel)'s Bot Chat — not starting a new chat."
                ))
            case .create:
                showChatOpenFailure(AppLocalization.string(
                    "Could not create \(bot.displayLabel)'s Bot Chat."
                ))
            case .title:
                showChatOpenFailure(AppLocalization.string(
                    "Could not title \(bot.displayLabel)'s Bot Chat — not starting a new chat."
                ))
            }
        }
        return false
    }

    /// Hermes answered an open of `bot`'s Bot Chat and didn't open it: the
    /// copy an earlier try left waiting on screen doesn't stand in for it.
    private func dropBotChatCopyHermesAnsweredFor(_ bot: BotProfile) {
        botChatOpenRefused = bot.name
        guard activeBotChatProfile.map({ profilesMatch($0, bot.name) }) == true else { return }
        dropCopyWaitingForHermes()
    }

    /// Shows what to do when the gateway doesn't serve the bot's profile:
    /// trying again can't help (issue 5233). False for any other error.
    private func showProfileMismatch(_ error: Error, for bot: BotProfile) -> Bool {
        guard let refusal = error as? RpcError, refusal.isProfileMismatch else { return false }
        dropBotChatCopyHermesAnsweredFor(bot)
        showChatOpenFailure(refusal.localizedDescription)
        return true
    }

    private func refuseBotChatConfirmation(_ bot: BotProfile, error: Error? = nil, transition: UInt64?) {
        guard chatViewportTransitionIsCurrent(transition) else { return }
        if error.map(Self.couldNotReachHermes) != true { dropBotChatCopyHermesAnsweredFor(bot) }
        showChatOpenFailure(AppLocalization.string(
            "Could not confirm \(bot.displayLabel)'s Bot Chat — not starting a new chat."
        ))
    }

    /// A rename names the profile's open Bot Chats too: the label each
    /// captured when it opened is the old name. An empty name lets the
    /// roster's label name them again.
    func renameCapturedBotChatLabels(for profile: String, to name: String) {
        guard let scope = ChatResumeStore.rpcProfileName(profile) else { return }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        for (sessionID, owner) in botChatSessionProfiles where owner == scope {
            botChatSessionLabels[sessionID] = label.isEmpty ? nil : label
        }
        // The saved selection carries the label for a cold launch too.
        if let saved = chatResumeCoordinator.lastSession(for: activeProfile), saved.kind == .bot,
           let botName = saved.botName, ChatResumeStore.rpcProfileName(botName) == scope {
            chatResumeCoordinator.relabelSession(
                .bot(botName: botName, label: label.isEmpty ? nil : label, sessionID: saved.sessionID),
                for: activeProfile
            )
        }
        if let open = activeBotChatProfile, ChatResumeStore.rpcProfileName(open) == scope {
            activeSessionTitle = label.isEmpty ? profileDisplayName(profile) : label
        }
    }

    func noteBotChatSession(
        _ sessionID: String?,
        profile: String,
        label: String? = nil
    ) {
        // The KEY is normalized exactly like every lookup that reads this map
        // (`botScopeProfile` normalizes its query ids), so a padded id cannot
        // register an entry the fast path will never find.
        guard let sessionID = ChatScrollIdentityNormalization.sessionID(sessionID),
              let scope = ChatResumeStore.rpcProfileName(profile) else { return }
        botChatSessionProfiles[sessionID] = scope
        // Which workspace the Bot Chat is opened from: its draft is kept
        // under that profile (issue 4127).
        if !profilesMatch(activeProfile, scope) {
            botChatWorkspaceProfiles[Self.botChatWorkspaceKey(scope), default: []]
                .insert(Self.botChatWorkspaceKey(activeProfile))
        }
        invalidateBotOwnershipCache()
        // A label that is only the profile id is no label: the roster's
        // displayLabel names the bot instead.
        // The main bot's label follows its Conduit name (the roster's), so
        // one saved before a rename isn't kept.
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty,
           label != profile.trimmingCharacters(in: .whitespacesAndNewlines), !BotManagement.isDefaultProfile(profile) {
            botChatSessionLabels[sessionID] = label
        }
    }

    /// A profile's spelling in `botChatWorkspaceProfiles`: profile names
    /// match without case or padding (`profilesMatch`).
    static func botChatWorkspaceKey(_ profile: String) -> String {
        profile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    #if DEBUG
    func noteBotChatSessionForTesting(_ sessionID: String, profile: String) {
        noteBotChatSession(sessionID, profile: profile)
    }

    /// The bot profile a conversation is scoped to, or nil for an ordinary
    /// conversation. Test-only read of the in-memory registry, so a test can
    /// pin WHICH scope a restored conversation would address.
    func botConversationProfileForTesting(_ sessionID: String) -> String? {
        botConversationProfile(for: sessionID)
    }

    func persistedTailProfileForTesting(_ sessionID: String) -> String {
        persistedTailProfile(for: sessionID)
    }

    /// The ids a chat's voice call cards and Resume Call match it by.
    func chatOwnSessionIDsForTesting(_ sessionID: String) -> Set<String> {
        chatOwnSessionIDs(for: sessionID)
    }

    /// The saved review rows a chat shows when its history loads.
    func cachedReviewRowsForTesting(_ sessionID: String) -> [ChatMessage] {
        mergeCachedReviews(into: [], sessionId: sessionID)
    }

    /// The saved local notes a chat shows when its history loads.
    func cachedLocalNoteRowsForTesting(_ sessionID: String) -> [ChatMessage] {
        mergeLocalNotes(into: [], sessionId: sessionID)
    }

    /// The ownership verdict a cross-profile decision would reach for this
    /// profile, so tests can pin all three cases without driving a switch.
    func profileOwnershipVerdictForTesting(_ profile: String) -> ProfileOwnershipVerdict {
        profileOwnershipVerdict(for: profile)
    }

    func adoptActiveSessionForWidgetTesting(_ sessionID: String) {
        setActiveSessionState(id: sessionID)
    }

    /// Whether the ownership match for a name was spelled exactly, so a test can
    /// pin the diagnostic copy's input without driving a routed push.
    func botProfileMatchForTesting(_ profile: String) -> (name: String, isExact: Bool)? {
        botOwnership.botProfileMatch(for: profile)
    }

    /// Simulates the next connection boundary for evidence freshness: the roster
    /// on hand becomes unverified (as it does at every connect/reconnect)
    /// without clearing it, so a test can pin that absence stops being evidence.
    func unverifyBotRosterForCurrentConnectionForTesting() {
        botRosterVerifiedForCurrentConnection = false
    }

    /// Drops the in-memory bot-chat registry AND its captured labels — the
    /// two pieces `invalidateBotModeState` clears — while leaving the durable
    /// reference in place, so a test can pin that the reference alone still
    /// resolves the conversation's scope. The roster is deliberately left
    /// alone: tests that need the server-identity boundary drive
    /// `prepareChatResumeForConnection`, which also clears the resume store.
    func clearBotChatRegistryForTesting() {
        botChatSessionProfiles.removeAll()
        botChatSessionLabels.removeAll()
        botChatWorkspaceProfiles.removeAll()
        invalidateBotOwnershipCache()
    }
    #endif

    /// The bot whose chat is open, if the open conversation is a Bot Chat:
    /// the same evidence the resume's scope reads (`botScopeProfile`: this
    /// run's registry, the roster, the saved last-chat reference). The
    /// registry alone is empty after a relaunch or a server boundary until
    /// the resume lands, so a Bot Chat back from the background read as the
    /// workspace's chat for that second: its title the bot's, its composer
    /// and reply headers the workspace profile's (issue 2025).
    /// Acting for another combined dashboard's chat open in place, the
    /// miss falls back to that dashboard's own bots naming the open id (its
    /// kept roster, else Bots Home's read), as `farBotChatProfile` does: a
    /// kept runtime that never read its roster, with the open under an id
    /// its registry hasn't heard, otherwise read as its main profile's chat,
    /// its reply rows named and faced as the dashboard on screen's main bot
    /// (build 283).
    var activeBotChatProfile: String? {
        guard let activeSessionId else { return nil }
        if let profile = botScopeProfile(forSessionIDs: [activeSessionId], workspaceProfile: activeProfile) {
            return profile
        }
        guard let dashboardID = farChatDashboardIDInScope,
              let open = ChatScrollIdentityNormalization.sessionID(activeSessionId) else { return nil }
        return farBot(named: [open], in: dashboardID)?.name
    }

    /// Whose window background the open chat and the sheets over it (Model,
    /// Context) show: its bot's, on its own dashboard for a far chat; nil, the
    /// Everywhere one, in a group room (desktop#1265).
    var conversationBackgroundOwner: ConduitBackgroundOwner? {
        guard activeRoomSurface == nil else { return nil }
        return ConduitBackgroundOwner(dashboard: farChat?.dashboardID ?? activeDashboardID, profile: conversationIdentityProfile)
    }

    /// The profile the open conversation's agent identity draws from: the
    /// owning bot's profile inside a Bot Chat, else the active workspace
    /// profile. The working line's glow tint follows this, so a Bot Chat
    /// breathes in the bot's color, not the workspace's.
    /// Another combined dashboard's chat open in place: its own bot or
    /// profile, read on its runtime.
    var conversationIdentityProfile: String {
        guard chatOnScreenIsInScope else {
            let unreachable = farChat.flatMap { farBotChatProfile(in: $0.dashboardID) } ?? composerOwnerProfile
            return onChatRuntimeValue(unreachable: unreachable) { conversationIdentityProfile }
        }
        return activeBotChatProfile ?? activeProfile
    }

    /// The agent identity the open conversation presents — the owning bot
    /// inside a Bot Chat (its label, picture and Desktop color), else the
    /// active workspace profile's name and photo. Everything drawn over
    /// the open conversation's replies — the settled and streaming headers,
    /// the working line, the composer's placeholder, the reaction chips —
    /// renders THIS, so a Bot Chat never presents the workspace's (the
    /// default profile's) name and picture instead of the bot the user is
    /// talking to.
    /// Another combined dashboard's chat open in place presents its own
    /// bot or profile, read on its runtime (its roster, its names and
    /// pictures), never the dashboard on screen's.
    var conversationAgentIdentity: ConversationAgentIdentity {
        guard chatOnScreenIsInScope else {
            // Its runtime gone: its bot (a far Bot Chat's, from its own
            // dashboard's Bot Chat registry) or its profile, named and faced by its own
            // dashboard's bots as Bots Home read them, else the profile's
            // own name, never the dashboard on screen's for it.
            let botProfile = farChat.flatMap { farBotChatProfile(in: $0.dashboardID) }
            let profile = botProfile ?? composerOwnerProfile
            let farBot = farChat.flatMap { combinedDashboardBots[$0.dashboardID]?.bots }?
                .first { $0.name.caseInsensitiveCompare(profile) == .orderedSame }
            let unreachable: ConversationAgentIdentity
            if botProfile != nil {
                unreachable = ConversationAgentIdentity(
                    name: farBot?.displayLabel ?? profile,
                    photoURL: nil,
                    botFace: farBot.map { bot in
                        ConversationAgentIdentity.BotFace(
                            name: bot.name, colorString: bot.shownColor, image: nil, starterFace: bot.starterFace
                        )
                    }
                )
            } else {
                unreachable = ConversationAgentIdentity.workspace(name: farBot?.displayLabel ?? profile, photoURL: nil, profile: profile)
            }
            return onChatRuntimeValue(unreachable: unreachable) { conversationAgentIdentity }
        }
        guard let botProfile = activeBotChatProfile else {
            // Another combined dashboard's ordinary chat, in its scope: its
            // profile named and faced by its own dashboard's bots, never a
            // same-named profile's here.
            if let dashboardID = farChatDashboardIDInScope {
                let farBot = farBotRoster(in: dashboardID).first { profilesMatch($0.name, activeProfile) }
                return ConversationAgentIdentity.workspace(
                    name: farBot?.displayLabel ?? profileDisplayName(activeProfile),
                    photoURL: farAvatarURL(for: farBot?.name ?? activeProfile, on: dashboardID),
                    profile: activeProfile
                )
            }
            return ConversationAgentIdentity.workspace(
                name: profileDisplayName(activeProfile),
                photoURL: profileAvatarURL(for: activeProfile),
                profile: activeProfile
            )
        }
        // linkedBot, not a bare name match: a bot renamed on the desktop
        // carries its old name in previousNames and must keep its picture
        // and color in an already-open chat.
        // The kept bots until Hermes answers, so a kept row's chat opens
        // with its face (#1533).
        let bot = Self.linkedBot(named: botProfile, in: shownBotRoster)
        return ConversationAgentIdentity(
            name: botChatDisplayLabel(profile: botProfile, rosterBot: bot),
            photoURL: nil,
            botFace: bot.map { bot in
                // Trimmed and emptied-to-nil so the equality key is
                // canonical: a gateway flipping between `""`, `" "` and
                // absence must not re-open settled rows over nothing.
                // Its starter face's color when Hermes keeps none.
                return ConversationAgentIdentity.BotFace(
                    name: bot.name,
                    colorString: bot.shownColor,
                    image: botAvatarImage(for: bot),
                    starterFace: bot.starterFace
                )
            }
        )
    }

    /// The name a Bot Chat presents for its owning bot: the label captured
    /// when the conversation was opened — the same string the nav title
    /// pinned, and the same captured-label-wins authority
    /// `sessionReference(forPersistedID:)` documents, so a roster refresh
    /// never renames the reply headers nor the title — else the roster's
    /// CURRENT label, else the capitalized profile name, like the rest of
    /// the chat surface.
    private func botChatDisplayLabel(profile: String, rosterBot: BotProfile?) -> String {
        let captured = activeSessionId
            .flatMap(ChatScrollIdentityNormalization.sessionID)
            .flatMap {
                botChatSessionLabels[$0]?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .flatMap { $0.isEmpty ? nil : $0 }
        return captured
            ?? savedBotChatLabel(profile: profile)
            ?? rosterBot?.displayLabel
            ?? profileDisplayName(profile)
    }

    /// The name the saved last-chat reference gives the open Bot Chat: the
    /// title's own (`botConversationTitle`, so a label that is only the
    /// profile id, or none, is the id capitalized), which the title shows
    /// after a relaunch before the resume captures a label again (issue
    /// 2025: the composer named another bot meanwhile). The main bot's
    /// follows its Conduit name, as `noteBotChatSession` keeps.
    private func savedBotChatLabel(profile: String) -> String? {
        guard !BotManagement.isDefaultProfile(profile),
              let saved = chatResumeCoordinator.lastSession(for: activeProfile),
              saved.kind == .bot,
              let open = ChatScrollIdentityNormalization.sessionID(activeSessionId),
              ChatScrollIdentityNormalization.sessionID(saved.sessionID) == open else { return nil }
        return Self.botConversationTitle(for: saved)
    }

    #if DEBUG
    /// Test seam for the avatar cache the roster's pictures load into.
    func setBotAvatarImageForTesting(_ image: UIImage?, for bot: BotProfile) {
        botAvatarImages[bot.name] = image
    }
    #endif

    /// The bot profile an in-flight or active conversation belongs to, when
    /// that conversation is a canonical Bot Chat. Nil for ordinary sessions —
    /// the ordinary dashboard scope applies.
    func botConversationProfile(for sessionID: String) -> String? {
        // Normalized like the KEYS `noteBotChatSession` writes and like
        // `botScopeProfile`'s fast path: a padded id must not resolve in one
        // place and miss in the other, which would classify a Bot Chat as an
        // ordinary conversation and write the dashboard's title cache.
        guard let normalized = ChatScrollIdentityNormalization.sessionID(sessionID) else {
            return nil
        }
        return botChatSessionProfiles[normalized]
    }

    /// The store a conversation's persisted rows are read from: a Bot
    /// Chat's bot profile, resolved exactly like the resume's scope
    /// (`botScopeProfile`), else the workspace. The registry alone is empty
    /// after a relaunch or a server boundary; the read then asked the
    /// workspace's store, got 404, took it for a Hermes without the history
    /// route and resumed with the whole transcript, which on a long Bot
    /// Chat outgrew the socket and dropped the connection after every send.
    func persistedTailProfile(for sessionID: String) -> String {
        botScopeProfile(forSessionIDs: [sessionID], workspaceProfile: activeProfile) ?? activeProfile
    }

    /// The bot whose store keeps a conversation (`botScopeProfile`), nil
    /// for the workspace's own chats: a Bot Chat's files are listed from
    /// there.
    func botStoreProfile(forSessionIDs sessionIDs: [String]) -> String? {
        botScopeProfile(forSessionIDs: Set(sessionIDs), workspaceProfile: activeProfile)
    }

    /// The presentation-cache namespace for a conversation. Canonical Bot
    /// Chats are partitioned under their OWN profile so presentation rows
    /// and pending decision cards survive dashboard-profile switches and
    /// reconcile under the same key they were written with; ordinary
    /// conversations resolve to the dashboard profile exactly as before.
    func presentationProfile(for sessionID: String?) -> String {
        guard let sessionID else { return activeProfile }
        // Same authority chain as the resume scope: a restored Bot Chat must
        // reconcile its presentation under the bot's namespace even when this
        // process never opened it (relaunch) and the roster has not answered.
        // The active conversation contributes its aliases only for ITSELF —
        // another conversation's ids must never inherit that namespace.
        // The addressed id ONLY: the scroll identity's aliases can include the
        // conversation this one replaced, and a foreign bot id must never
        // namespace an ordinary conversation's presentation.
        return botScopeProfile(forSessionIDs: [sessionID]) ?? activeProfile
    }

    @discardableResult
    func openSession(_ sessionId: String) async -> Bool {
        await openSessionOutcome(sessionId) == .opened
    }

    /// `openSession` with its outcome, for a caller that must tell a
    /// superseded open (navigation, never a failure) from a failed one.
    func openSessionOutcome(_ sessionId: String) async -> SessionOpenOutcome {
        await performSessionOpen(sessionId, reusing: nil)
    }

    /// The header names the chat as the tap pushes it: the bar sizes its
    /// title as the push starts, and the open below names the chat a turn
    /// later, so the pushed header showed the last chat's name, then the
    /// new one cut to that width until the push ended (iPhone 16 Pro Max,
    /// 2026-11-15). Only a listed chat of this profile that isn't a bot's,
    /// the ones the open itself names the same way.
    /// Without a client the open stops before it switches chats, so the
    /// chat on screen keeps its title. A saved row opens by its stored id,
    /// found the way the open finds it.
    private func nameChatBeingOpened(_ sessionId: String) {
        let listedChats = sessions + cronSessions
        guard client != nil,
              botConversationProfile(for: sessionId) == nil,
              let listed = listedChats.first(where: {
                  $0.id == sessionId || $0.alternateIds.contains(sessionId)
              }) ?? listedChats.first(where: { $0.storedSessionId == sessionId }),
              sessionBelongsToProfile(listed, profile: activeProfile) else { return }
        updateActiveSessionTitle(for: listed.id)
    }

    /// `onFailure` runs when the open failed (not when a newer navigation
    /// superseded it), told whether this open's own reconcile heard the
    /// resume's not found (4007) for a chat that isn't a Kanban worker.
    @discardableResult
    /// `onFailed` runs then too, told whether Hermes refused the chat (gone,
    /// or another one), which the same open would hear again.
    func requestOpenSession(
        _ sessionId: String,
        conversationProfile: String? = nil,
        onFailure: (@MainActor (_ sessionWasNotFound: Bool) -> Void)? = nil,
        onFailed: (@MainActor (_ refused: Bool) -> Void)? = nil
    ) -> Task<Bool, Never> {
        // A tap on the chat the list closed over shows it, under any of its
        // ids (issue 4390).
        // An id another listed chat owns isn't this one's (leftChatIsChatOnScreen).
        if sessionId == activeSessionId || leftChatIsChatOnScreen(sessionId) {
            chatListClosedForOpen = nil
        }
        // Tapping the chat already open and settled reads it, and nothing
        // else: it shows Hermes' rows as they stand, streamed in live, so a
        // second open would only read them again and drop rows Load earlier
        // brought in (issue 1825). The scroll stays where it is, as a
        // re-tap of the same chat always left it.
        // So does tapping it while Hermes can't be reached: there is nothing
        // newer to read, and the reconnect resumes it where it stands.
        if openChatIsSettled(as: sessionId) || openChatStandsOffline(as: sessionId) {
            cancelExplicitSessionOpen()
            widgetLaunchCoordinator.supersede()
            // Under any of its ids.
            chatListClosedForOpen = nil
            noteActiveChatSeen()
            clearChatOpenFailure()
            // A tapped reply push still lands at its reply (issue 4225).
            if opensAtPushedReply(sessionId, row: nil) {
                chatReplyStartLanding = .latestReply
                chatReplyStartLandingRequest &+= 1
            }
            return Task { true }
        }
        cancelExplicitSessionOpen()
        nameChatBeingOpened(sessionId)
        let requestID = UUID()
        explicitSessionOpenRequestID = requestID
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            let open = await self.performSessionOpenNotingRefusal(
                sessionId, reusing: nil, conversationProfile: conversationProfile
            )
            let outcome = open.outcome
            if outcome == .failed || outcome == .restoreFailed, !Task.isCancelled {
                onFailure?(open.sessionWasNotFound)
                onFailed?(open.refused)
            }
            let opened = outcome == .opened
            // Tapping a chat reads it, even when it was already the open one
            // (the id didn't change, so activeSessionId's didSet stayed quiet).
            if opened { self.noteActiveChatSeen() }
            guard self.explicitSessionOpenRequestID == requestID else { return opened }
            self.explicitSessionOpenRequestID = nil
            self.explicitSessionOpenTask = nil
            // The open the list closed for didn't happen: the chat under it
            // is the one on screen again, read from its next listing on
            // (issue 4390). Not after a restore that failed for now: the
            // tapped chat stays on screen under its Retry.
            if !opened, outcome != .restoreFailed { self.releaseChatListHold() }
            return opened
        }
        explicitSessionOpenTask = task
        return task
    }

    /// The chat on screen is `sessionId`'s (the same id, or one its Chats
    /// row lists beside the open one), connected, with its own rows up and
    /// nothing under way: no open, reconcile, restoration or room, no turn.
    /// A viewport transition still waiting for the chat's layout finishes on
    /// its own, as it would have under the open the tap no longer starts.
    func openChatIsSettled(as sessionId: String) -> Bool {
        guard let activeSessionId,
              client != nil,
              isConnected,
              turnState == .idle,
              !messages.isEmpty,
              offlineChatPresentation == nil,
              reconciliation == nil,
              chatResumeRestorationRequest == nil,
              chatPickedFromSavedList == nil,
              activeRoomSurface == nil,
              explicitSessionOpenTask == nil,
              // The chat on screen is the dashboard in scope's: one id can
              // name chats on two Hermes, and another dashboard's open goes on.
              chatOnScreenDashboardID == activeDashboardID else { return false }
        return openChatAnswers(to: sessionId, openAs: activeSessionId)
    }

    /// The chat on screen is `sessionId`'s with its own rows up, and Hermes
    /// can't be reached: opening it again would take them down for nothing.
    private func openChatStandsOffline(as sessionId: String) -> Bool {
        guard let activeSessionId,
              !isConnected,
              !messages.isEmpty,
              offlineChatPresentation == nil,
              reconciliation == nil,
              chatPickedFromSavedList == nil,
              activeRoomSurface == nil,
              explicitSessionOpenTask == nil,
              chatOnScreenDashboardID == activeDashboardID else { return false }
        return openChatAnswers(to: sessionId, openAs: activeSessionId)
    }

    /// `sessionId` is the open chat's own id, or one its one Chats row
    /// lists beside it.
    private func openChatAnswers(to sessionId: String, openAs open: String) -> Bool {
        if open == sessionId { return true }
        let rows = (sessions + cronSessions).filter { $0.nestingIDs.contains(sessionId) }
        guard rows.count == 1, let row = rows.first else { return false }
        return row.nestingIDs.contains(open)
    }

    func cancelExplicitSessionOpen() {
        explicitSessionOpenRequestID = nil
        explicitSessionOpenTask?.cancel()
        explicitSessionOpenTask = nil
    }

    /// Why an open did not complete. A SUPERSEDED open (a newer navigation
    /// owns the viewport transition) is navigation state, never a failure:
    /// callers must not publish failure text for it, even when the newer
    /// navigation re-opened the SAME session id.
    enum SessionOpenOutcome {
        case opened
        case superseded
        case failed
        /// The restore failed for now over rows that stay on screen, under
        /// the chat's Retry pill. A tap leaves the chat up; anything that
        /// would act on the chat takes it as failed.
        case restoreFailed
    }

    private func performSessionOpen(
        _ sessionId: String,
        reusing viewportTransitionGeneration: UInt64?,
        presentationMigrationSessionIDs: Set<String> = [],
        conversationProfile: String? = nil,
        preferredTitle: String? = nil,
        widgetLease: WidgetLaunchLease? = nil
    ) async -> SessionOpenOutcome {
        await performSessionOpenNotingRefusal(
            sessionId,
            reusing: viewportTransitionGeneration,
            presentationMigrationSessionIDs: presentationMigrationSessionIDs,
            conversationProfile: conversationProfile,
            preferredTitle: preferredTitle,
            widgetLease: widgetLease
        ).outcome
    }

    /// `performSessionOpen`, also saying whether a `.failed` open was
    /// refused for good (#789): the conversation belongs to another
    /// workspace, Hermes doesn't have it (4007), or Hermes resumed a
    /// different one. Any other failure (a dropped connection, a read that
    /// timed out) can pass on another try.
    /// `withoutHermes`: Hermes can't be reached and the chat's saved copy
    /// is wanted (`showKeptBotChat`), so nothing is asked of it.
    private func performSessionOpenNotingRefusal(
        _ sessionId: String,
        reusing viewportTransitionGeneration: UInt64?,
        presentationMigrationSessionIDs: Set<String> = [],
        conversationProfile: String? = nil,
        preferredTitle: String? = nil,
        widgetLease: WidgetLaunchLease? = nil,
        withoutHermes: Bool = false
    ) async -> (outcome: SessionOpenOutcome, refused: Bool, sessionWasNotFound: Bool) {
        // A failure before this open's reconcile reports no verdict and
        // leaves the reconcile flags alone: they may be another flow's,
        // read back after its own hop (#1918).
        let openingClient = client
        guard openingClient != nil || withoutHermes else { return (.failed, false, false) }
        // From the tap to Hermes' rows, for a device trace (#1533).
        let signposter = ResponsivenessSignposts.signposter
        let opening = signposter.beginInterval("Chat open", id: signposter.makeSignpostID())
        defer { signposter.endInterval("Chat open", opening) }
        // A session open takes the viewport back from any open room. A room
        // surface is presentation-only (never session state), so closing it
        // here cannot disturb the conversation being opened; the room stays
        // in the roster, resumable with one tap. The chat shows where the
        // room was, once this open has named it below: a refused or
        // superseded open hands the room's screen to nothing, rather than
        // to the chat that was open before the room. Nothing awaits in
        // between, so the shell reads the handoff only after it's settled.
        let closedRoom = activeRoomSurface != nil
        if closedRoom {
            closeRoomSurface()
        }
        let previousTurnState = turnState
        // The catalog-ownership guard protects ORDINARY opens from another
        // dashboard profile's rows. A bot open carries the conversation's
        // profile explicitly (its canonical row may legitimately surface in
        // the raw catalog as a stray from older server data), so the guard
        // would only misfire here.
        // A saved chat's row opens by its stored session id.
        let listedSession = (sessions + cronSessions).first(where: {
            $0.id == sessionId || $0.alternateIds.contains(sessionId)
        }) ?? (sessions + cronSessions).first(where: { $0.storedSessionId == sessionId })
        if conversationProfile == nil,
           let session = listedSession, !sessionBelongsToProfile(session, profile: activeProfile) {
            showChatOpenFailure(AppLocalization.string("That conversation belongs to another workspace. Switch profiles to open it."))
            return (.failed, true, false)
        }
        // Read before the open marks it read: an unread chat lands at the
        // start of its first unread reply once its transcript is in (#365,
        // issue 5670). A tapped reply push's chat, which the list may not
        // know has a new reply yet, lands at its latest (issue 4225).
        let opensPushedReply = opensAtPushedReply(sessionId, row: listedSession)
        let opensUnreadReply = opensPushedReply || (listedSession.map { isSessionUnread($0) } ?? false)
        let replyLanding = opensPushedReply ? .latestReply : listedSession.map { unreadReplyLanding($0) } ?? .latestReply
        let transitionGeneration: UInt64
        if let viewportTransitionGeneration {
            guard chatViewportTransitionIsCurrent(
                generation: viewportTransitionGeneration
            ) else { return (.superseded, false, false) }
            transitionGeneration = viewportTransitionGeneration
        } else {
            transitionGeneration = beginExplicitChatViewportTransition(ownedBy: widgetLease)
        }
        guard widgetLease?.isCurrent != false else { return (.superseded, false, false) }
        guard chatViewportTransitionIsCurrent(generation: transitionGeneration) else {
            return (.superseded, false, false)
        }
        markChatViewportReplacement(opensNotedChat: true)
        // Atomically switch session identity BEFORE clearing the transcript.
        // This prevents stale stream events from the old session falling
        // through `eventBelongsToActiveSession` and repopulating the
        // cleared message array while reconciliation is in flight.
        flushPendingPresentationCache()
        // The chat on screen is kept and is being replaced: its owner,
        // taken before this open noted its ids, has done its job.
        outgoingBotChatCopyOwner = nil
        let openedIdentity = captureConversationIdentity(
            for: sessionId,
            scopeProfile: conversationProfile
        )
        let token = beginReconciliation()
        let acceptedSessionIDs = knownSessionIDs(for: sessionId)
        // A bot chat is not the dashboard workspace's ORDINARY selection, but
        // it IS the conversation the user is viewing: the recorded reference
        // carries its kind, so the Sessions surface never adopts it while a
        // cold launch still restores exactly what was on screen. Ownership
        // comes from the bot registry (seeded above), never the id's shape.
        // A chat left after Load earlier keeps its older rows for coming
        // back to it (issue 1825); the reconcile below takes them.
        keepLeftBackfilledTranscript()
        // A chat left mid-reply, followed since (stage 2): it shows while
        // the chat opens, and stays followed until the open lands.
        let leftReply = followedChat(answering: acceptedSessionIDs.union([sessionId]))
        setActiveSessionState(id: sessionId)
        if closedRoom { roomHandedTo = .openedChat }
        keepDelegateAgents(of: acceptedSessionIDs)
        messages = []
        // A chat with a saved copy shows it while Hermes sends the transcript
        // (#1352): a Bot Chat the copy kept when it was left, any other the
        // one on the phone.
        // A known Bot Chat opened the ordinary way (a notification, a link)
        // is still the bot's: the registry names it.
        if let leftReply, presentBackgroundChat(leftReply, openedAs: sessionId) {
            // Its rows and the reply as far as it got, newer than any copy.
        } else if let bot = conversationProfile ?? botConversationProfile(for: sessionId) {
            presentKeptBotChatCopy(bot: bot, openedAs: sessionId, title: preferredTitle)
        } else if let listedSession {
            presentSavedCopyWhileOpening(
                listedSession,
                openedAs: sessionId,
                transition: transitionGeneration,
                reconcileToken: token
            )
        } else if isWorkstreamSession(sessionId) {
            presentSavedWorkstreamWhileOpening(sessionId, transition: transitionGeneration, reconcileToken: token)
        }
        // Explicit navigation owns the chat surface from here. A chat picked
        // in the saved list, or opened with a saved copy, keeps that copy up
        // until its own transcript replaces it (`messages`' didSet), rather
        // than blanking first.
        if offlineChatPresentation?.picked?.sessionIDs.contains(sessionId) != true {
            dismissOfflineChatPresentation()
        }
        // An unread chat left while its latest turn ran lands at that turn's
        // reply start now, from the saved rows: Hermes' rows have the same
        // start and replace them in place, so the chat doesn't move when
        // they land (#1533). A copy whose turn has a reply waits for Hermes'
        // rows, which can start a newer turn below it.
        let landsFromSavedRows = opensUnreadReply && showsOfflineChatCopy
            && Self.savedRowsEndMidTurn(offlineChatPresentation?.displayedMessages ?? [])
        chatReplyStartLanding = replyLanding
        if landsFromSavedRows { chatReplyStartLandingRequest &+= 1 }
        shownChat.replyStartLandingOwed = opensUnreadReply && !landsFromSavedRows ? token : nil
        persistedTranscriptWindow = nil
        // Freshness evidence belongs to the conversation it was captured
        // for; the reconcile below re-establishes it authoritatively.
        resetTranscriptLifecycleEvidence()
        clearStreamingText()
        shownChat.activeAssistantMessageId = nil
        resetReasoningTurn()
        // A canonical Bot Chat carries its own title (the bot's display
        // label) and must never write the catalog's wire title — or any
        // title — into the dashboard profile's persisted title cache. Both
        // conditions are required: the parameter covers the roster's own
        // open, and the registry covers a KNOWN bot conversation opened
        // through the ordinary path (`requestOpenSession` and friends,
        // which pass no conversation profile).
        if conversationProfile == nil,
           botConversationProfile(for: sessionId) == nil {
            let task = botWork.workstream(forSession: [sessionId])?.item.shownTitle
            if listedSession == nil, task != nil || isWorkstreamSession(sessionId) {
                // No row in the list to take one from: its task's, never
                // the title of the chat it was opened from.
                activeSessionTitle = task ?? AppLocalization.string("New conversation")
            } else {
                updateActiveSessionTitle(for: sessionId)
            }
        }
        if let preferredTitle, !preferredTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            activeSessionTitle = preferredTitle
        }
        let reconciled: Bool
        if let openingClient, !withoutHermes {
            reconciled = await reconcile(
                sessionId: sessionId,
                using: openingClient,
                token: token,
                acceptedSessionIDs: acceptedSessionIDs,
                conversationIdentity: openedIdentity,
                requiredViewportTransitionGeneration: transitionGeneration,
                presentationMigrationSessionIDs: presentationMigrationSessionIDs,
                conversationProfile: conversationProfile,
                widgetLease: widgetLease
            )
        } else {
            reconciled = false
            shownChat.reconciliationWasIdentityRejected = false
            shownChat.reconciliationSessionWasNotFound = false
            shownChat.reconciliationCouldNotReachHermes = true
            settleReconciliation(token)
        }
        // The picked chat's saved copy has done its job: its own transcript
        // (or none, for an empty chat) is up, or the open failed. Unless it
        // failed only because Hermes couldn't be reached: then the copy is
        // the chat until the reconnect resumes it in place. Or unless the
        // restore failed for now over that copy: its rows are what the
        // Couldn't-restore pill sits over, and the Retry re-opens.
        let keepsCopyForRetry = !reconciled && !Task.isCancelled
            && shownChat.reconciliationToken == token
            && openChatOpenFailureCanBeRetried
        if chatViewportTransitionIsCurrent(generation: transitionGeneration) {
            if !reconciled, !Task.isCancelled, widgetLease?.isCurrent != false, !keepsCopyForRetry,
               openCouldNotReachHermes(token: token, client: openingClient) {
                keepCopyWaitingForHermes(
                    openedAs: sessionId,
                    listed: listedSession,
                    isBotChat: (conversationProfile ?? botConversationProfile(for: sessionId)) != nil
                )
            } else if !keepsCopyForRetry,
                      offlineChatPresentation?.picked?.sessionIDs.contains(sessionId) == true {
                dismissOfflineChatPresentation()
            }
        }
        guard widgetLease?.isCurrent != false else {
            // The widget launch expired with nothing newer on screen: settle
            // like a failed open, so the composer doesn't stay synchronizing
            // a transcript this open will never publish.
            if chatViewportTransitionIsCurrent(generation: transitionGeneration) {
                settleReconciliation(token)
                finishChatViewportTransition(generation: transitionGeneration)
                if turnState == .synchronizing { turnState = .idle }
            }
            return (.superseded, false, false)
        }
        guard chatViewportTransitionIsCurrent(generation: transitionGeneration) else {
            return (.superseded, false, false)
        }
        if !reconciled {
            finishChatViewportTransition(generation: transitionGeneration)
            if Task.isCancelled, turnState == .synchronizing {
                turnState = previousTurnState
            }
            // This open still owns the viewport, so the reconcile failure is
            // genuine (identity rejection and friends set their own message).
            // Read before any await: the flags describe the reconcile above,
            // unless another reconcile (an automatic resume of another chat)
            // began meanwhile and set them for its own chat (#1918).
            let verdictIsOwn = shownChat.reconciliationToken == token
            // A followed chat goes on being followed, unless Hermes no
            // longer has it: a refusal that may pass keeps its rows.
            if let leftReply, verdictIsOwn && shownChat.reconciliationListedSessionIsGone {
                releaseFollowedChat(answering: leftReply.sessionIDs)
            }
            // A restore that failed for now over rows on screen leaves the
            // chat where it is: its pill offers the Retry, and walking the
            // person back out of the chat took that away. A chat Hermes
            // refused or no longer has still ends the open.
            if verdictIsOwn, !Task.isCancelled, openChatOpenFailureCanBeRetried {
                return (.restoreFailed, false, false)
            }
            return (
                .failed,
                verdictIsOwn && (shownChat.reconciliationWasIdentityRejected || shownChat.reconciliationSessionWasNotFound),
                verdictIsOwn && shownChat.reconciliationSessionWasNotFound && !shownChat.reconciliationWasKanbanWorker
            )
        }
        // Landed: the chat's own transcript has taken over from a followed
        // copy of it.
        if let leftReply { releaseFollowedChat(answering: leftReply.sessionIDs) }
        landAtOwedReplyStart(reconcileToken: token)
        clearChatOpenFailure()
        return (.opened, false, false)
    }

    /// Whether an open that failed did so only because Hermes couldn't be
    /// reached. An open a reconnect overtook (its client replaced, or its
    /// reconcile begun anew) lost its connection too: the reconnect's own
    /// resume brings the chat.
    private func openCouldNotReachHermes(token: UUID, client: HermesClient?) -> Bool {
        if shownChat.reconciliationToken == token { return shownChat.reconciliationCouldNotReachHermes }
        return self.client !== client || !isConnected
    }

    /// An open that couldn't reach Hermes keeps the chat's saved copy up,
    /// under the offline banner, until the reconnect resumes the chat in
    /// place. A chat opened before its copy was read off the phone gets it
    /// here, and one with no copy says so once Hermes is known to be away,
    /// rather than showing nothing.
    private func keepCopyWaitingForHermes(openedAs sessionID: String, listed: SessionSummary?, isBotChat: Bool) {
        guard activeSessionId == sessionID, messages.isEmpty, let dashboardID = activeDashboardID else { return }
        if offlineChatPresentation?.picked?.sessionIDs.contains(sessionID) == true {
            offlineChatPresentation?.waitForHermes()
            hideRestoreErrorUnderCopyWaitingForHermes()
            return
        }
        // Another combined dashboard's chat shows only the copy its open put
        // up: its scope is gone by the time a read comes back.
        guard !isBotChat, actingOnRuntimeOnScreen else { return }
        let profile = activeProfile
        let durableID = listed.map { $0.storedSessionId ?? $0.id } ?? sessionID
        let picked = OfflineChatPresentation.PickedChat(
            title: listed?.title ?? activeSessionTitle,
            sessionIDs: Set(listed?.nestingIDs ?? []).union([sessionID, durableID]),
            durableSessionID: durableID
        )
        func present(_ saved: OfflineCachedTranscript?) {
            var copy = OfflineChatPresentation(
                dashboardID: dashboardID,
                profile: profile,
                snapshot: OfflineChatSnapshot(lastSessionID: nil, sessions: [], transcripts: []),
                displayedTranscript: saved,
                picked: picked
            )
            copy.waitsForHermes = true
            offlineChatPresentation = copy
            hideRestoreErrorUnderCopyWaitingForHermes()
        }
        if !isConnected { present(nil) }
        let transition = chatViewportTransitionGeneration
        offlineChatCache.readTranscript(durableID, dashboardID: dashboardID, profile: profile) { [weak self] saved in
            // Still this chat's open, with nothing from Hermes since.
            guard let self, let saved,
                  self.chatViewportTransitionIsCurrent(generation: transition),
                  self.activeSessionId == sessionID,
                  self.activeDashboardID == dashboardID,
                  self.activeProfile == profile,
                  self.messages.isEmpty,
                  self.shownChat.reconciliationCouldNotReachHermes || self.reconciliation != nil,
                  self.offlineChatPresentation.map({ $0.waitsForHermes && $0.displayedTranscript == nil }) ?? true
            else { return }
            present(saved)
        }
    }

    /// The banner over a copy waiting for Hermes says it can't be reached:
    /// the failed resume's own error under it would say it twice. While the
    /// connection still counts as up the error stays, as nothing else says
    /// what went wrong.
    func hideRestoreErrorUnderCopyWaitingForHermes() {
        guard !isConnected, copyWaitsForHermes,
              let shown = shownChat.chatErrorShown, shown.isRestoreFailure,
              errorMessage == shown.message else { return }
        errorMessage = nil
    }

    /// Hermes answered for the chat a copy was waiting for, and it isn't
    /// coming (gone, refused): the copy comes down with nothing on its way.
    func dropCopyWaitingForHermes() {
        guard copyWaitsForHermes else { return }
        dismissOfflineChatPresentation()
    }

    /// What a failed restore leaves of the saved copy that stood in for its
    /// chat. A failure that can pass keeps the copy, under the pill's Retry
    /// (Eric, 2026-12-24). One that never reached Hermes has it wait for the
    /// reconnect. A refusal takes it down: a read-only chat doesn't stay up
    /// with nothing on its way. The same goes for the page of its history
    /// drawn while Hermes resumed it.
    func settleSavedCopyAfterFailedRestore(canBeRetried: Bool) {
        guard let copy = offlineChatPresentation else { return }
        guard copy.isPickedChat else {
            // The launch's own, which had no rows until the page: it stays
            // as it was before them.
            if copy.isHistoryPage, !canBeRetried, !shownChat.reconciliationCouldNotReachHermes {
                offlineChatPresentation = OfflineChatPresentation(
                    dashboardID: copy.dashboardID, profile: copy.profile, snapshot: copy.snapshot, displayedTranscript: nil
                )
            }
            return
        }
        if canBeRetried {
            guard savedCopyIsTheOpenChats else { return }
            offlineChatPresentation?.keepForRetry()
        } else if copy.waitsForHermes || copy.keptForRetry || copy.isHistoryPage {
            if shownChat.reconciliationCouldNotReachHermes {
                offlineChatPresentation?.waitForHermes()
            } else {
                dismissOfflineChatPresentation()
            }
        }
    }

    /// The chat on screen is its saved copy because its open couldn't reach
    /// Hermes (`OfflineChatPresentation.waitsForHermes`).
    var copyWaitsForHermes: Bool { offlineChatPresentation?.waitsForHermes == true }

    /// That copy with nothing bringing its chat: its open got no answer in
    /// time while the connection still counts as up, so no reconnect is on
    /// its way either. It's a read-only copy, under the offline banner,
    /// whose Retry connects again and resumes the chat.
    var copyWaitsWithNothingComing: Bool {
        guard copyWaitsForHermes, chatIsConnected, reconciliation == nil else { return false }
        // Another combined dashboard's chat has its own connection: this
        // one's recovery brings it nothing.
        return farChatDashboardID != nil
            || !isConnecting && reconnectTask == nil && activeAutomaticSyncOperation == nil
    }

    /// Says an open failed: the chat couldn't be opened, or isn't there any
    /// more. It's the open's word, not the chat's, so it stays across chat
    /// switches until a chat opens fine (issue 3317: it stayed red over
    /// every chat opened after, for as long as Conduit ran).
    func showChatOpenFailure(
        _ message: String,
        sessionIDs: Set<String> = [],
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        // Which open failed, by where it said so: the text can't go in the
        // timeline (it names the chat), and "an open failed" alone doesn't
        // say what tried to open a chat on a plain return to the app.
        let source = "\(file)".split(separator: "/").last.map(String.init) ?? "\(file)"
        noteConnectionStep("\(ConnectionTimeline.chatOpenFailedLabel) (\(source):\(line))")
        errorMessage = message
        chatOpenFailureShown = message
        chatOpenFailureSessionIDs = Set(sessionIDs.compactMap(ChatScrollIdentityNormalization.sessionID))
    }

    /// A chat opened fine (any chat, or the same one tried again): an open's
    /// failure still on the line is old news. Anything written over it since
    /// (a sign-in, a setting, the chat's own error) stays.
    func clearChatOpenFailure() {
        guard let shown = chatOpenFailureShown else { return }
        chatOpenFailureShown = nil
        chatOpenFailureSessionIDs = []
        if errorMessage == shown { errorMessage = nil }
        // A failure that landed while a room covered the chat waits behind
        // it; it goes too, or the room closing would bring it back.
        if chatErrorBehindRoom == shown { chatErrorBehindRoom = nil }
    }

    /// A chat's resume landed on screen by any way (an open, or the reload a
    /// return to the app or a reconnect runs): a failure to open that same
    /// chat is old news, whether it shows or a tapped push's route still
    /// holds it for its end. Without this, a push's open that failed while
    /// Conduit was still reconnecting said "Could not open …" over the chat
    /// the return had just loaded, and kept saying it.
    func noteChatLanded(sessionIDs landed: Set<String>) {
        // Ids as the scroll identity keeps them, on both sides.
        let sessionIDs = Set(landed.compactMap(ChatScrollIdentityNormalization.sessionID))
        guard !sessionIDs.isEmpty else { return }
        if let failure = notificationRouteFailure, !failure.sessionIDs.isDisjoint(with: sessionIDs) {
            notificationRouteFailure = nil
        }
        if chatOpenFailureShown != nil, !chatOpenFailureSessionIDs.isDisjoint(with: sessionIDs) {
            clearChatOpenFailure()
        }
    }

    /// Whether saved rows end in a turn with no reply yet: the user's latest
    /// message has only steps after it, or nothing. Its reply starts where
    /// it will when Hermes' rows are in.
    nonisolated static func savedRowsEndMidTurn(_ rows: [ChatMessage]) -> Bool {
        guard let user = rows.lastIndex(where: { $0.role == .user }) else { return false }
        return !rows[(user + 1)...].contains { $0.isAssistantReply }
    }

    /// How a notification open ended, for the route that retries it (#789):
    /// `.retry` is a read or switch that can succeed once the connection or
    /// the session catalog is ready; `.failed` means don't retry and say no
    /// more: usually the open already told the user why it can't, or
    /// something opened since owns the screen (a room open a newer
    /// navigation superseded). `.unverified` is a
    /// `.retry` whose failure has something to tell the user (the dashboard
    /// didn't connect, the workspace couldn't be checked): the route says it
    /// only once its window runs out, so a retry that passes shows no error.
    enum NotificationOpenOutcome: Equatable {
        case opened
        case retry
        case unverified(String)
        case failed
        /// The open needs a switch that would end the call running: it
        /// opens once that call has ended.
        case afterCall
        /// A newer navigation took the screen while it opened (Back, a chat
        /// the user opened): the route stands down, saying nothing, and
        /// isn't tried again, so it never takes the screen back (issue 3587).
        case superseded
    }

    /// What an attempt that no longer owns the open answers. A newer tap's
    /// run, or a reconnect's, cancelled it and decides for it (`.retry`,
    /// which the route drops as cancelled). A move of the user's own since
    /// it began (Back, another chat, another tap's open) stands it down; a
    /// transition Conduit began by itself (a refresh) leaves it to retry.
    /// A call from Hermes still opens its chat, where its voice runs, so
    /// its route goes on trying.
    func notificationOpenOvertakenOutcome(for target: ConduitNotificationTarget, attempt id: UUID) -> NotificationOpenOutcome {
        if Task.isCancelled || target.call != nil { return .retry }
        guard let start = notificationOpenAttemptStart, start.id == id else { return .superseded }
        return start.navigation == chatNavigationGeneration ? .retry : .superseded
    }

    /// Whether the user went somewhere (Back, another chat) since the
    /// route's latest attempt for `target` ended: its retry stands down
    /// rather than take the screen back (issue 3587). A call's route goes
    /// on, as `notificationOpenOvertakenOutcome` says.
    func notificationRouteWasLeft(for target: ConduitNotificationTarget) -> Bool {
        guard target.call == nil, let last = lastNotificationOpenAttempt, last.target == target else { return false }
        return last.navigation != chatNavigationGeneration
    }

    /// A new tap's route starts: an earlier route's attempt is no measure
    /// of where the user went since.
    func forgetNotificationOpenAttempt() {
        lastNotificationOpenAttempt = nil
    }

    /// The chat's screen left every tab by the user's own pop (Back, the
    /// edge swipe, Close beside the list): a move of theirs, so a route
    /// waiting to retry stands down (issue 3610), and so does an attempt
    /// opening meanwhile (issue 3621). A route that closed a room's screen
    /// itself marked that pop as its own (`routeClosesChatScreen`): it
    /// passes once, uncounted.
    func noteChatScreenLeft() {
        if routeClosesChatScreen {
            routeClosesChatScreen = false
            return
        }
        guard !NotificationRouteScope.running else { return }
        chatNavigationGeneration &+= 1
        chatScreenLeaves &+= 1
    }

    /// The shell's room screen went with the room: a close of the route's
    /// own pops it unless something stayed pushed, in which case no pop
    /// will come to take the mark (issue 3621).
    func settleRouteChatScreenClose(popped: Bool) {
        if !popped { routeClosesChatScreen = false }
    }

    /// One open with no retry after it, so an `.unverified` failure says why
    /// at once. Only a call's own open uses it: that never spares calls, so
    /// it never gets `.afterCall`, which needs the route's wait (ConduitApp).
    func openNotificationTarget(_ target: ConduitNotificationTarget) async -> Bool {
        let outcome = await openNotificationTargetOutcome(target)
        if case .unverified(let message) = outcome {
            errorMessage = message
            discardNotificationRouteFailure(for: target)
        } else if outcome == .retry {
            // One attempt, never retried: a failure the route held back for
            // a retry is this open's last word.
            publishNotificationRouteFailure(for: target)
        }
        return outcome == .opened
    }

    /// A notification tap reads the chat list again before it opens only
    /// when the list on hand lacks the chat: reading the whole list took
    /// 2-3 s on a long one (897 rows), seconds more over a remote dashboard,
    /// and the tap waited for it. A chat the list holds opens at once, and
    /// the list is read again after (Eric, 2026-11-04, issue 1724; answered
    /// calls first did this, 2026-11-02). A notification with no durable id
    /// opens at once only when its id is a row's stored id: a runtime id can
    /// be handed to another conversation, so a row that matches it alone
    /// may not be the notification's chat.
    /// A bot's workstream never needs it: it isn't in the list here (Hermes
    /// hides an open one, and this app leaves a resolved one out), so the
    /// read can't find its row and only held the open up for seconds
    /// (Eric's build 248 test, a secondary bot's work link or card).
    nonisolated static func notificationOpenNeedsAuthoritativeRead(
        target: ConduitNotificationTarget,
        catalog: [SessionSummary],
        isWorkstream: Bool = false
    ) -> Bool {
        if isWorkstream { return false }
        // The route resolves to the payload's durable id first, so that id
        // must be on hand too, or the bot-chat check would miss its row.
        guard catalogListsSession(target.sessionId, in: catalog) else { return true }
        guard let durable = target.durableSessionID else {
            return !catalogListsStoredSession(target.sessionId, in: catalog)
        }
        return !catalogListsSession(durable, in: catalog)
    }

    /// How a notification's open read the chat list before it.
    enum NotificationOpenListRead: Equatable {
        /// The list on hand had the chat: nothing read.
        case onHand
        /// The newest page had it (a chat new since the list was read).
        case newestPage
        /// The whole list was read.
        case fullList
        /// A read failed, or the open was overtaken meanwhile.
        case failed
        /// The row a tap in All's list named lists the chat: nothing read
        /// before the open, the whole list after it.
        case listedByTap
    }

    /// The row a tap in All's list named (`ConduitNotificationTarget.listedRow`),
    /// once the profile in use is that row's own: the chat's open takes it
    /// as listed. Another dashboard's or another profile's row doesn't count.
    func routeListedRow(_ target: ConduitNotificationTarget) -> SessionSummary? {
        guard let row = target.listedRow, row.combinedDashboardID == nil,
              target.dashboardID.map({ $0 == activeDashboardID }) ?? true,
              sessionBelongsToProfile(row, profile: activeProfile) else { return nil }
        return row
    }

    /// The chat list a notification's open reads first, when the list on
    /// hand lacks its chat: the newest page, where a chat just started or
    /// just written in sits, and the whole list only when that page doesn't
    /// have it either or its read failed. A failed newest page says nothing
    /// in the composer: the whole list's read after it reports, if it fails
    /// too. The whole list was read every time: 4303 rows in
    /// 42 to 75 s on one host, 200 to a page, so a call from a chat started
    /// moments before sat on "Opening conversation" past a minute and its
    /// voice never came (a support report's retest, 2026-12-05). The open
    /// reads the rest after it, as a list on hand's does.
    func notificationOpenListRead(
        _ target: ConduitNotificationTarget,
        transitionGeneration: UInt64,
        attemptIsCurrent: () -> Bool = { true }
    ) async -> NotificationOpenListRead {
        let isWorkstream = isWorkstreamSession(target.sessionId)
        func needsRead() -> Bool {
            Self.notificationOpenNeedsAuthoritativeRead(
                target: target,
                catalog: sessions + cronSessions,
                isWorkstream: isWorkstream
            )
        }
        guard needsRead() else { return .onHand }
        // A tap in All's list read the row from Hermes for this profile
        // moments ago: the open takes it, as a far chat's open takes its
        // tapped row (`seedFarChatList`), and the list is read after, as
        // the newest page's open does. Waiting for the profile's whole list
        // first held the tap 1.3-2.8 s on Gridania, the chat's own resume
        // taking 0.4-0.7 s of it.
        // The row is Hermes' own listing of the chat in its profile, so a
        // row with no stored id counts too: the check a push's bare runtime
        // id needs (it can name another chat by now) isn't this one's.
        if let listed = routeListedRow(target),
           Self.catalogListsSession(target.sessionId, in: [listed]) {
            // An on-hand row under the same runtime id that names another
            // stored chat is older than All's (Hermes reused the id): All's
            // row stands in for it, so the route resolves the tapped chat.
            let sameChat = { (row: SessionSummary) in
                row.id == listed.id && row.storedSessionId == listed.storedSessionId
            }
            // The route reads `sessions` first, so the stale twin goes from
            // there even when the cron rows hold the chat; a row sharing the
            // id that is the tapped chat's own stays.
            if !sessions.contains(where: sameChat) {
                sessions.removeAll { row in
                    row.id == listed.id && row.storedSessionId != nil
                        && row.storedSessionId != listed.storedSessionId
                }
                if !cronSessions.contains(where: sameChat) { sessions.insert(listed, at: 0) }
            }
            return .listedByTap
        }
        // Unconfirmed until a listing says the newest page was the whole
        // list: a read that a later one beat lists nothing of its own.
        var olderPagesDeferred = true
        // The scheduled runs don't hold the tap either: they're read after
        // the open, or with the whole list when the page lacks the chat. A
        // host with 3,965 of them took 10 s to answer (issue 5173). Only a
        // scheduled run's own notification needs them first.
        var cronDeferred = true
        let newestListed = await loadSessions(
            forceRefresh: true,
            requiredViewportTransitionGeneration: transitionGeneration,
            reportsFailure: false,
            deferringOlderPages: true,
            cronFollowsTheTap: !Self.notificationNamesACronRun(target),
            listedNewestPageOnly: { olderPagesDeferred = $0 },
            listedBeforeCron: { cronDeferred = $0 }
        )
        // A newer open took over meanwhile: it reads its own list.
        guard attemptIsCurrent(), chatViewportTransitionIsCurrent(generation: transitionGeneration) else { return .failed }
        if newestListed {
            // The whole list fit on that page: nothing more to read.
            guard olderPagesDeferred || cronDeferred else { return .fullList }
            if !needsRead() { return .newestPage }
        }
        // A scheduled-run read that just failed isn't waited for again, unless
        // the notification is a scheduled run's own.
        return await loadSessions(
            forceRefresh: true,
            requiredViewportTransitionGeneration: transitionGeneration,
            cronWaitsAfterFailure: !Self.notificationNamesACronRun(target)
        ) ? .fullList : .failed
    }

    /// Whether a notification is a scheduled run's own: Hermes names each
    /// run's chat `cron_<job>_<time>`.
    nonisolated static func notificationNamesACronRun(_ target: ConduitNotificationTarget) -> Bool {
        [target.sessionId, target.durableSessionID].contains { $0?.hasPrefix("cron_") == true }
    }

    /// Whether `sessionID` is a row's stored (durable) id.
    nonisolated static func catalogListsStoredSession(_ sessionID: String, in catalog: [SessionSummary]) -> Bool {
        guard let wanted = ChatScrollIdentityNormalization.sessionID(sessionID) else { return false }
        return catalog.contains { row in
            row.storedSessionId.map { ChatScrollIdentityNormalization.sessionID($0) == wanted } ?? false
        }
    }

    /// Whether `sessionID` names a row of `catalog`: its id, stored id or
    /// one of its alternates.
    nonisolated static func catalogListsSession(_ sessionID: String, in catalog: [SessionSummary]) -> Bool {
        guard let wanted = ChatScrollIdentityNormalization.sessionID(sessionID) else { return false }
        return catalog.contains { row in
            ([row.id, row.storedSessionId].compactMap { $0 } + row.alternateIds)
                .contains { ChatScrollIdentityNormalization.sessionID($0) == wanted }
        }
    }

    /// Routes a notification to its originating profile/session without
    /// allowing the ordinary cold-start session restoration to win first.
    /// `asRoute`: false for an open the user asked for that goes the route's
    /// way (a room's chat in another profile): it isn't the route's own run,
    /// so it counts as the user's move and records no attempt (issue 3610).
    func openNotificationTargetOutcome(_ target: ConduitNotificationTarget, asRoute: Bool = true) async -> NotificationOpenOutcome {
        // The user's moves while it runs (`chatNavigationGeneration`; the
        // route's own opens, in its scope, don't count): one it would retry
        // stands down instead, on any of its paths (a far dashboard's chat
        // or room, a hosted room), and so does a retry after one since
        // (`notificationRouteWasLeft`, issue 3587).
        // The user's own open is one move of theirs, counted once here; its
        // opens inside, like a route's, don't count again.
        if !asRoute { chatNavigationGeneration &+= 1 }
        let navigation = chatNavigationGeneration
        var outcome = await NotificationRouteScope.$running.withValue(true) {
            await openNotificationTargetOutcomeRouted(target)
        }
        if asRoute, !Task.isCancelled {
            lastNotificationOpenAttempt = (target, navigation)
            if outcome == .retry, target.call == nil, chatNavigationGeneration != navigation {
                outcome = .superseded
            }
        }
        // A wait's notification whose id the open resolved to another (a
        // runtime id from an older notifier): its card is in the chat that
        // opened, so the reveal names that one (issue 1705).
        // Only this tap's own reveal: a newer tap's stays (issue 3057).
        if outcome == .opened, let type = target.type, NeedsYouStore.notificationTypes.contains(type),
           let reveal = pendingNeedsYouReveal, reveal.opening == (target.durableSessionID ?? target.sessionId),
           !isShowingChat(for: reveal),
           let opened = activeSessionId, !opened.isEmpty {
            pendingNeedsYouReveal = NeedsYouReveal(opening: opened)
        }
        return outcome
    }

    private func openNotificationTargetOutcomeRouted(_ target: ConduitNotificationTarget) async -> NotificationOpenOutcome {
        widgetLaunchCoordinator.supersede()
        // Where an open for a call from Hermes stopped (#449).
        var traceStage = "dashboard check"
        defer { HermesCallTrace.shared.note("Chat open ended at: \(traceStage)") }
        // Switching dashboard or profile ends a call that's running, so an
        // open that needs a switch stops while one runs. A call from Hermes
        // opening its own chat (answered, or its notification tapped, a
        // missed call's included) still switches: talking to Hermes leaves
        // the other call.
        let sparesCalls = target.call == nil
        // A chat link can be tapped again once the call ends; a tapped
        // notification is gone, so it waits for the call instead.
        let callOutcome: NotificationOpenOutcome = target.isChatLink ? .failed : .afterCall
        // Dashboard ownership gate (#148 / B3): a push from dashboard A is
        // never processed against active dashboard B, even when profile,
        // session, and request ids all collide. A push belonging to another
        // KNOWN dashboard switches to it first — the decision card is
        // recorded only after the owning dashboard is active, so it can
        // never land in the outgoing dashboard's state. Unknown or unscoped
        // identities fail closed.
        switch NotificationDashboardOwnership.resolve(
            targetDashboardID: target.dashboardID,
            hasMalformedDashboardID: target.hasMalformedDashboardID,
            activeDashboardID: activeDashboardID,
            savedDashboardIDs: savedDashboardRegistry.dashboards.map(\.id),
            targetGatewayID: target.relayGatewayID,
            activeDashboardGatewayIDs: activeDashboardRelayGatewayIDs
        ) {
        case .route:
            guard connection != nil else {
                traceStage = "dashboard check (not connected)"
                return .retry
            }
        case .switchFirst(let dashboardID):
            // Another combined dashboard's chat opens in place, as its Chats
            // row does, on its own runtime through its kept connection. No
            // switch, so a call goes on.
            if let outcome = await openFarNotificationInPlace(target, in: dashboardID) {
                traceStage = "dashboard check (another combined dashboard, in place)"
                // One that didn't open (its kept socket dropped, a read
                // timed out) is tried again, as a switch's open would be;
                // a newer tap replaces it meanwhile. One Hermes refused
                // isn't (issue 3057).
                return outcome
            }
            traceStage = "dashboard check (switching to another saved dashboard)"
            // A notification tapped during a call, or a chat link routed
            // before one started, stops here when switching dashboards would
            // tear that call down. A live call on the phone goes on across a
            // switch inside the combined group (no-switch stage 2).
            if sparesCalls, isCallEndingDashboardSwitch(to: dashboardID) {
                traceStage = "call in progress"
                showCallRefusal(target.isChatLink
                    ? AppLocalization.string("End the call to open a chat in another workspace.")
                    : AppLocalization.string("This notification opens in the other workspace when the call ends."))
                return callOutcome
            }
            await switchDashboard(to: dashboardID)
            // The switch flipped `isConnected`, which restarts this route's
            // task; the run it restarted opens the tap once the dashboard is
            // connected, so this one stops (issue 1888).
            if Task.isCancelled { return .retry }
            guard isConnected, activeDashboardID == dashboardID, client != nil else {
                // The switch failed: the target stays selected with its
                // sign-in/repair surface, and the notification routes
                // nowhere. No other dashboard is auto-connected.
                let message = AppLocalization.string("Could not connect to that dashboard to open this notification.")
                // A restore that failed on the network reconnects by itself,
                // and the reconnect retries the tap (the dashboard is active
                // now, so without switching again). Signing in is the user's
                // step, and another dashboard picked meanwhile owns the
                // screen: neither passes on a retry.
                guard activeDashboardID == dashboardID, !showLogin else {
                    errorMessage = message
                    return .failed
                }
                return .unverified(message)
            }
        case .failClosed(let failure):
            switch failure {
            case .unrecognizedDashboard:
                traceStage = "dashboard check (unrecognized dashboard)"
                errorMessage = AppLocalization.string("This notification belongs to a dashboard this device doesn't recognize. Add that dashboard again to continue.")
            case .unscopedPush:
                traceStage = "dashboard check (unscoped push)"
                errorMessage = AppLocalization.string("This notification predates multi-dashboard pairing. Update the notifier on the sending gateway and pair it again to continue.")
            }
            return .failed
        }
        // A turn's reply, failure, background task or approval in a group
        // room this Hermes hosts opens the room, where an approval has its
        // card: the chat it names is the bot's hidden one there, not a chat
        // to open (issue 2064). Rooms are the dashboard's, whichever
        // profile's bot it was, so no profile switch.
        if let roomID = target.roomID {
            traceStage = "group room"
            return await openNotificationRoom(roomID)
        }
        // An approval one of your agents waits for in a room someone else
        // hosts: its notification names the hidden chat the turn runs in,
        // which approval.respond can't answer for, so its card opens
        // instead (RoomApprovals.swift). It can't open over a call's screen.
        if case .approval(let sessionKey, _, _) = target.decision, target.call == nil, canAnswerRoomApprovals {
            traceStage = "room approval check"
            let keys = [sessionKey, target.durableSessionID, target.sessionId].compactMap { $0 }
            if let approval = await roomApproval(matching: keys) {
                // A newer tap or a reconnect started this route over meanwhile.
                guard !Task.isCancelled else { return .retry }
                guard !isVoiceCallInProgress else {
                    showCallRefusal(AppLocalization.string("This approval opens when the call ends."))
                    return callOutcome
                }
                presentedRoomApproval = approval
                return .opened
            }
        }
        if await opensPulseScreen(for: target) {
            traceStage = "pulse"
            return .opened
        }
        traceStage = "open start"
        // An approval's or a question's notification lands on its card, as
        // the Needs you list's Open does (issue 1705).
        if let type = target.type, NeedsYouStore.notificationTypes.contains(type) {
            pendingNeedsYouReveal = NeedsYouReveal(opening: target.durableSessionID ?? target.sessionId)
        }
        let (notificationAttemptID, transitionGeneration) = beginNotificationOpenAttempt(for: target)
        defer { endNotificationOpenAttempt(id: notificationAttemptID, transitionGeneration: transitionGeneration) }
        guard notificationOpenAttemptIsCurrent(
            id: notificationAttemptID,
            transitionGeneration: transitionGeneration
        ) else { return notificationOpenOvertakenOutcome(for: target, attempt: notificationAttemptID) }
        // A push is a Bot Chat decision when its CONVERSATION is a bot's
        // canonical chat, never because of the profile it names. Every Hermes
        // profile is listed by `profiles.list` (the Bots roster), and the
        // notifier stamps its own profile on every push, so a name match would
        // refuse every push once the roster had loaded, including replies and
        // background turns from the workspace the dashboard is showing. The
        // refusal copy still reads the name the PUSH carried, so a case-only
        // match keeps its own diagnostic.
        if notificationTargetIsBotChat(target) {
            traceStage = "bot chat"
            return await routeBotOwnedNotification(
                target,
                notifiedProfile: target.profile ?? "",
                attemptID: notificationAttemptID,
                transitionGeneration: transitionGeneration
            )
        }
        let targetProfile = notificationProfileID(target.profile)
        // What a notification or a chat link for another profile says when a
        // call keeps it from switching; nil for a call's own open.
        let profileCallRefusal: String? = sparesCalls
            ? (target.isChatLink
                ? AppLocalization.string("End the call to open a chat in another profile.")
                : AppLocalization.string("This notification opens in the other profile when the call ends."))
            : nil
        // A workstream its bot's work lists is no Bot Chat: there's nothing
        // to ask the roster or the profile, and each question held its open
        // a round trip or more before the profile switched.
        let opensKnownWorkstream = botWork.workstreamProfile(
            forSession: [target.durableSessionID ?? target.sessionId],
            of: targetProfile
        ) != nil
        if let notified = target.profile, let targetProfile,
           targetProfile != activeProfile,
           !opensKnownWorkstream,
           botModePhase != .gatewayUnsupported {
            // Crossing into another profile reads the roster as ABSENCE
            // evidence (this conversation is no bot's chat), so it must be
            // evidence from NOW. The roster is otherwise loaded once per
            // connection and when the Bots surface opens, which leaves a
            // window: a Bot Chat created after that load is missing from a
            // roster that still reports `.available`. One refresh at this
            // user-initiated decision (single-flight, epoch-fenced) closes it,
            // and a refresh that fails leaves the evidence unverifiable, which
            // refuses.
            traceStage = "bot roster"
            await refreshBotRoster()
            // The refresh ALWAYS suspends (it creates or joins a task), so
            // this attempt must re-prove it still owns the route before it
            // reads the evidence or writes an error: a newer tap can have
            // replaced the attempt and begun its own viewport transition
            // while this one was waiting.
            guard notificationOpenAttemptIsCurrent(
                id: notificationAttemptID,
                transitionGeneration: transitionGeneration
            ) else { return notificationOpenOvertakenOutcome(for: target, attempt: notificationAttemptID) }
            if notificationTargetIsBotChat(target) {
                // Opened in Bots, never by switching: making the bot's
                // profile this dashboard's workspace would turn its Bot Chat
                // into the workspace's own context.
                traceStage = "bot chat"
                return await routeBotOwnedNotification(
                    target,
                    notifiedProfile: notified,
                    attemptID: notificationAttemptID,
                    transitionGeneration: transitionGeneration
                )
            }
            guard botEvidenceIsAvailable else {
                // No usable Bot Mode evidence (the roster could not be
                // loaded): the conversation may be a bot's chat, and adopting
                // its profile would hand it the workspace's context. Fail
                // closed rather than guess. The roster can load on a retry
                // (it's read again above), so nothing is adopted until then.
                // During a call that retry waits for the call to end, as the
                // switch would: retried now, it could run out of time first.
                if let profileCallRefusal, isCallEndingProfileSwitch {
                    traceStage = "call in progress (bot roster)"
                    showCallRefusal(profileCallRefusal)
                    return callOutcome
                }
                return .unverified(AppLocalization.string(
                    "Could not verify that workspace for this notification. Reconnect and try again."
                ))
            }
            // Ask the TARGET profile for its canonical Bot Chat before
            // adopting it: the exact-title lookup reads the lineage tip
            // server-side, so a Bot Chat that compacted since the roster was
            // read is still recognized here, BEFORE the switch rather than
            // after it. A failed lookup proves nothing and fails closed.
            traceStage = "bot chat lookup"
            let pushesCanonicalChat: Bool
            do {
                pushesCanonicalChat = try await notificationTargetIsCanonicalChat(
                    target,
                    of: targetProfile
                )
            } catch {
                guard notificationOpenAttemptIsCurrent(
                    id: notificationAttemptID,
                    transitionGeneration: transitionGeneration
                ) else { return notificationOpenOvertakenOutcome(for: target, attempt: notificationAttemptID) }
                // A lookup that failed proves nothing either way: it is
                // asked again on a retry, and nothing is adopted until then.
                // During a call, the retry waits for the call to end.
                if let profileCallRefusal, isCallEndingProfileSwitch {
                    traceStage = "call in progress (bot chat lookup)"
                    showCallRefusal(profileCallRefusal)
                    return callOutcome
                }
                return .unverified(AppLocalization.string(
                    "Could not verify that workspace for this notification. Reconnect and try again."
                ))
            }
            guard notificationOpenAttemptIsCurrent(
                id: notificationAttemptID,
                transitionGeneration: transitionGeneration
            ) else { return notificationOpenOvertakenOutcome(for: target, attempt: notificationAttemptID) }
            if pushesCanonicalChat {
                traceStage = "bot chat"
                return await routeBotOwnedNotification(
                    target,
                    notifiedProfile: notified,
                    canonicalProfile: targetProfile,
                    attemptID: notificationAttemptID,
                    transitionGeneration: transitionGeneration
                )
            }
        }
        if let notified = target.profile, let targetProfile,
           targetProfile == activeProfile,
           !opensKnownWorkstream,
           botModePhase != .gatewayUnsupported,
           // The list on hand shows the push's chat as an ordinary chat: a
           // compacted Bot Chat's tip is hidden from it, so the lookup has
           // nothing to find, and it held every tap a round trip on the
           // gateway's serial lane before the chat screen moved.
           !listOnHandShowsOrdinaryChat(for: target) {
            // Same lookup for a push on the profile already on screen: a Bot
            // Chat that compacted since the roster was read is hidden from
            // the session catalog, so only the canonical lookup can name its
            // tip. No profile is adopted here, so a failed lookup does not
            // block the push; the catalog check below still applies.
            traceStage = "bot chat lookup"
            let pushesCanonicalChat = (try? await notificationTargetIsCanonicalChat(
                target,
                of: targetProfile
            )) ?? false
            guard notificationOpenAttemptIsCurrent(
                id: notificationAttemptID,
                transitionGeneration: transitionGeneration
            ) else { return notificationOpenOvertakenOutcome(for: target, attempt: notificationAttemptID) }
            if pushesCanonicalChat {
                traceStage = "bot chat"
                return await routeBotOwnedNotification(
                    target,
                    notifiedProfile: notified,
                    canonicalProfile: targetProfile,
                    attemptID: notificationAttemptID,
                    transitionGeneration: transitionGeneration
                )
            }
        }
        if let targetProfile, targetProfile != activeProfile {
            // A call can have started (one from Hermes needs no tap) while
            // the checks above waited on the gateway; a notification or a
            // chat link never ends it with the switch.
            if let profileCallRefusal, isCallEndingProfileSwitch {
                traceStage = "call in progress"
                showCallRefusal(profileCallRefusal)
                return callOutcome
            }
            traceStage = "profile switch"
            guard await switchProfile(
                to: targetProfile,
                reusing: transitionGeneration,
                refusingCallsWith: profileCallRefusal
            ) else {
                // A call that started during the switch refuses it the
                // same way, and says so; a navigation since stands it down;
                // anything else may pass on a retry.
                guard sparesCalls, isCallEndingProfileSwitch else {
                    return notificationOpenAttemptIsCurrent(id: notificationAttemptID, transitionGeneration: transitionGeneration)
                        ? .retry : notificationOpenOvertakenOutcome(for: target, attempt: notificationAttemptID)
                }
                traceStage = "call in progress (profile switch)"
                return callOutcome
            }
        }
        guard notificationOpenAttemptIsCurrent(
            id: notificationAttemptID,
            transitionGeneration: transitionGeneration
        ) else {
            return notificationOpenOvertakenOutcome(for: target, attempt: notificationAttemptID)
        }
        if let targetProfile, activeProfile != targetProfile { return .retry }
        guard client != nil else { return .retry }
        showSidebar = false

        // Pushes can arrive before this device has seen the scheduled run.
        // Replace the cached catalog first, then prefer the catalog's stored
        // ID for the notification's runtime/alternate ID. Otherwise the next
        // cold-start recovery only sees the old normal-session list and jumps
        // back to its newest entry.
        // Do not share the sidebar refresh guard here. A chat the list on
        // hand lacks takes one authoritative read even if a visual refresh
        // is already in progress, otherwise it can resolve against the stale
        // catalog. When the list already holds the chat, the route resolves
        // against that list: reading the whole list again took 2-3 s on a
        // long list (897 rows, Ul'dah 2026-11-02). A row that matches the
        // notification's id by any of its ids is its chat even if the host
        // has since rotated its runtime id, and the read after the open
        // brings the row up to date (issue 1724).
        var readsListAfterOpen = false
        // The list on hand had the chat: the list is read again after an
        // open that landed or that Hermes refused.
        var openedFromListOnHand = false
        defer {
            if readsListAfterOpen {
                // Quiet: the chat opened, and a failed list read after it
                // is no error on it; the list's poll reads again.
                Task { @MainActor [weak self] in
                    _ = await self?.loadSessions(
                        forceRefresh: true,
                        requiredViewportTransitionGeneration: nil,
                        reportsFailure: false,
                        cronWaitsAfterFailure: true
                    )
                }
            }
        }
        switch await notificationOpenListRead(target, transitionGeneration: transitionGeneration, attemptIsCurrent: {
            notificationOpenAttemptIsCurrent(id: notificationAttemptID, transitionGeneration: transitionGeneration)
        }) {
        case .onHand:
            traceStage = "session list (on hand)"
            openedFromListOnHand = true
        case .newestPage:
            traceStage = "session list (newest page)"
            // The older pages or the scheduled runs weren't read: they are
            // after it, whatever the open's outcome or route (a Bot Chat's
            // returns before the check below).
            readsListAfterOpen = true
        case .listedByTap:
            traceStage = "session list (row tapped in All)"
            // The tapped row stands in for the profile's list until it is
            // read after the open, whatever the open's outcome.
            readsListAfterOpen = true
        case .fullList:
            traceStage = "session list"
        case .failed:
            traceStage = "session list"
            return notificationOpenAttemptIsCurrent(id: notificationAttemptID, transitionGeneration: transitionGeneration)
                ? .retry : notificationOpenOvertakenOutcome(for: target, attempt: notificationAttemptID)
        }
        traceStage = "bot chat check"
        guard notificationOpenAttemptIsCurrent(
            id: notificationAttemptID,
            transitionGeneration: transitionGeneration
        ) else {
            return notificationOpenOvertakenOutcome(for: target, attempt: notificationAttemptID)
        }
        let requestedID = target.sessionId
        // The catalog is fresh, or (for an answered call) already lists the
        // call's chat; its labeled rows are committed to the identity index,
        // so resolution runs through the
        // evidence hierarchy: explicit durable id from the payload, catalog
        // alias, confirmed index alias — and only then the legacy raw
        // runtime resume. An unknown runtime id is never reinterpreted as
        // some other conversation's durable id.
        let route = NotificationSessionResolver.route(
            target: target,
            catalog: sessions + cronSessions,
            identityIndex: conversationIdentityIndex,
            profile: activeProfile
        )
        // Last look at Bot Chat ownership, with the fresh catalog of the
        // (now active) profile: a Bot Chat linked to its canonical id only
        // through the row's lineage root or aliases goes to Bots before it
        // opens as this workspace's conversation. The same row-level rules
        // the sessions list and resume selection use decide it. A
        // cross-profile Bot Chat already went to Bots before the switch, by
        // the target's canonical lookup.
        let routedIDs = Set([requestedID, route.resumeTargetID, route.durableSessionID].compactMap {
            ChatScrollIdentityNormalization.sessionID($0)
        })
        let botOwned = botOwnedSessionIDs
        if let botRow = sessions.first(where: { row in
            let rowIDs = Set([row.id, row.storedSessionId].compactMap { $0 } + row.alternateIds)
            return !rowIDs.isDisjoint(with: routedIDs)
                && (BotChatHygiene.isCanonicalBotChatRow(row, roster: botRoster)
                    || BotChatHygiene.isBotOwnedRow(row, botOwnedSessionIDs: botOwned)
                    || BotChatHygiene.isReservedCanonicalTitleRow(row))
        }) {
            traceStage = "bot chat"
            return await routeBotOwnedNotification(
                target,
                notifiedProfile: target.profile ?? activeProfile,
                rowIDs: Set([botRow.id, botRow.storedSessionId, botRow.lineageRootId].compactMap { $0 } + botRow.alternateIds),
                attemptID: notificationAttemptID,
                transitionGeneration: transitionGeneration
            )
        }
        // A decision raised while the app was backgrounded is delivered as a
        // structured payload on the notification (the one-shot gateway stream
        // event was missed). The card is recorded BEFORE the open — the
        // upcoming resume's `merge` restores it into the live transcript —
        // but persisted ONLY under the identity the push itself named
        // (`requestedID`): that id provably belonged to the notified
        // conversation at push time. The payload's durable claim is NOT
        // written while unproven — a rejected open must not leave a card
        // under a durable it merely claimed. When the open succeeds, the
        // admitted resume's consolidation migrates the card to the durable
        // key and retires the runtime key.
        if let decision = target.decision {
            let knownKeys = route.durableSessionID.map { durable in
                [route.resumeTargetID, requestedID, durable]
            } ?? [route.resumeTargetID, requestedID]
            recordNotificationDecision(
                decision,
                sessionIDs: knownKeys,
                cacheSessionIDs: [requestedID]
            )
        }
        traceStage = "session open"
        // A failure that isn't a refusal is retried with backoff, so the
        // error it sets is not the last word: it is put back below and
        // shown only if the window runs out with no chat opened.
        let routeErrorBeforeOpen = notificationRouteErrorSnapshot()
        let (outcome, refused, _) = await performSessionOpenNotingRefusal(
            route.resumeTargetID,
            reusing: transitionGeneration,
            // The push-named runtime id is a PRESENTATION MIGRATION SOURCE,
            // never an identity alias: a pending decision card recorded
            // under it before the open must be promoted into the admitted
            // durable conversation now that admission succeeded. On a
            // rejected open nothing migrates (the hook only runs on
            // admission success).
            presentationMigrationSessionIDs: [requestedID]
        )
        let opened = outcome == .opened
        // An open that landed, or one Hermes refused (the chat is gone, so
        // the list drops its row), reads the list after it; a superseded or
        // passing failure leaves it to the list's poll.
        if openedFromListOnHand { readsListAfterOpen = opened || refused }
        traceStage = "session open, \(outcome)"
        // Commit the payload's dual identity as positive evidence only once
        // the open actually succeeded — a failed resume (e.g. the durable
        // conversation was deleted server-side) must not leave a mapping
        // that dead-routes future notifications.
        if opened, let durable = route.durableSessionID {
            if let conflict = conversationIdentityIndex.record(
                runtimeID: requestedID,
                durableID: durable,
                profile: activeProfile,
                source: .notification
            ) {
                sessionCatalogLog.fault(
                    "Notification identity conflict: runtime \(requestedID, privacy: .private(mask: .hash)) keeps confirmed durable \(conflict.confirmedDurableID, privacy: .private(mask: .hash)); payload claimed \(durable, privacy: .private(mask: .hash))"
                )
            }
        }
        if !opened, let decision = target.decision,
           let evictionKey = Self.pendingDecisionEvictionKey(for: decision) {
            // The claim was rejected: evict the pre-open card from the
            // push-named runtime key. Without this, the stale card would
            // still sit under that runtime id and a LATER legitimate open
            // of the true owner would promote it into the wrong durable
            // conversation.
            sessionPresentationCache.removePendingDecision(
                key: evictionKey,
                profile: presentationProfile(for: requestedID),
                sessionIDs: [requestedID]
            )
        }
        guard notificationOpenAttemptIsCurrent(
            id: notificationAttemptID,
            transitionGeneration: transitionGeneration
        ) else { return notificationOpenOvertakenOutcome(for: target, attempt: notificationAttemptID) }
        if opened {
            discardNotificationRouteFailure(for: target)
            return .opened
        }
        // Hermes answered that the conversation is gone, or is another one:
        // the same open would get the same answer. The authority's
        // `not_found` may pass, so it's tried again with the rest.
        if refused, !shownChat.reconciliationNotFoundMayPass {
            discardNotificationRouteFailure(for: target)
            return .failed
        }
        holdNotificationRouteFailure(for: target, restoring: routeErrorBeforeOpen, transition: transitionGeneration)
        return .retry
    }

    /// The error lines a notification route's open may write, taken before
    /// it starts: the chat's own and the one behind a room. The open can
    /// close a room on screen, so the line put back is the one showing then.
    struct NotificationRouteErrorSnapshot {
        let chatError: String?
        let errorBehindRoom: String?
        var roomWasShowing = false
    }

    func notificationRouteErrorSnapshot() -> NotificationRouteErrorSnapshot {
        NotificationRouteErrorSnapshot(
            chatError: errorMessage,
            errorBehindRoom: chatErrorBehindRoom,
            roomWasShowing: activeRoomSurface != nil
        )
    }

    /// A failure held for a route's end: the tap's route that said it, and
    /// the viewport transition of that route's latest attempt.
    /// The room epoch too: opening a room doesn't move the transition, and
    /// the words would land behind a room opened since (issue 2324).
    struct NotificationRouteFailure {
        let target: ConduitNotificationTarget
        let message: String
        var transition: UInt64
        var roomEpoch: Int
        /// The chat the route was opening: the push's ids, and the ones the
        /// failed open named. That chat landing makes the words unsaid.
        var sessionIDs: Set<String> = []
    }

    /// Another attempt is due: keep this attempt's words for the window's
    /// end, and put back whatever the line showing had said before, so a
    /// retry that opens the chat never leaves it wearing an error. An attempt
    /// that lost its answer without a message of its own leaves the earlier
    /// one standing, since that is still the last thing known.
    func holdNotificationRouteFailure(
        for target: ConduitNotificationTarget,
        restoring before: NotificationRouteErrorSnapshot,
        transition: UInt64
    ) {
        // A room still showing kept the chat's line behind it. One the open
        // closed took both lines with it (`closeRoomSurface`), so the chat
        // now showing had said nothing: the room's banner isn't its to wear.
        let earlier: String?
        if activeRoomSurface != nil {
            earlier = before.errorBehindRoom
        } else {
            earlier = before.roomWasShowing ? nil : before.chatError
        }
        if let failure = chatSyncErrorMessage, failure != earlier {
            let openNamed = failure == chatOpenFailureShown ? chatOpenFailureSessionIDs : []
            notificationRouteFailure = NotificationRouteFailure(
                target: target,
                message: failure,
                transition: transition,
                roomEpoch: groupRoomEpoch,
                sessionIDs: openNamed.union(Self.notificationRouteChatIDs(target))
            )
        }
        chatSyncErrorMessage = earlier
    }

    /// The chat a push's route opens, by the ids the push names.
    nonisolated static func notificationRouteChatIDs(_ target: ConduitNotificationTarget) -> Set<String> {
        Set([target.sessionId, target.durableSessionID].compactMap(ChatScrollIdentityNormalization.sessionID))
    }

    /// A route's attempt for `target` began transition `generation`: the
    /// failure an earlier attempt held now belongs to this one's screen, so
    /// a chat opened over it later makes it no longer this route's to say.
    /// Only one whose screen still showed as the attempt began
    /// (`heldWasCurrent`): after a chat the user opened in between, a
    /// retry that fails too must not say it there (issue 2324).
    func noteNotificationRouteAttempt(
        for target: ConduitNotificationTarget,
        transition generation: UInt64,
        heldWasCurrent: Bool
    ) {
        guard notificationRouteFailure?.target == target else { return }
        guard heldWasCurrent else {
            notificationRouteFailure = nil
            return
        }
        // The transition only: a room opened since the held attempt doesn't
        // move it, so the room's epoch stays as the attempt saw it and its
        // words stay unsaid. An attempt that fails holds its own epoch.
        notificationRouteFailure?.transition = generation
    }

    /// The stable decision key a push-delivered card was recorded under
    /// (`approval:<sessionKey>` / `clarify:<requestId>`) — used to evict a
    /// pre-open card when its open is rejected. Batch clarifies share the
    /// scalar key shape via their relay request id.
    static func pendingDecisionEvictionKey(
        for decision: PendingDecisionPayload
    ) -> String? {
        switch decision {
        case .approval(let sessionKey, _, _):
            return "approval:\(sessionKey)"
        case .clarify(let requestId, _, _):
            return "clarify:\(requestId)"
        case .clarifyBatch(let requestId, _):
            return "clarify:\(requestId)"
        }
    }

    /// Caches a push-delivered decision card so the resume merge can restore
    /// it. The card is recorded as pending and answerable through the existing
    /// `respondToApproval` path; the bounded unconfirmed marker is stamped by
    /// `SessionPresentationCache` so a stale card expires rather than lingering.
    /// The decision's session key must match one of the routed session
    /// identities — a mismatched key could not be answered via
    /// `approval.respond` and would only duplicate or contradict the live card.
    /// `cacheSessionIDs` is the (durable-owned) key set the card persists
    /// under; `sessionIDs` remains the answerability guard.
    /// The card a notification's clarify would draw, for matching it
    /// against Hermes' own card. Nil for an approval.
    static func notificationClarifyActivity(for decision: PendingDecisionPayload) -> ClarifyActivity? {
        switch decision {
        case .approval:
            return nil
        case let .clarify(requestId, question, choices):
            return ClarifyActivity(
                requestId: requestId,
                question: question,
                choices: choices.map { ClarifyChoice(label: $0, value: $0) },
                status: .pending,
                answer: nil,
                error: nil
            )
        case let .clarifyBatch(requestId, questions):
            return ClarifyActivity(requestId: requestId, questions: questions)
        }
    }

    func recordNotificationDecision(
        _ decision: PendingDecisionPayload,
        sessionIDs: [String],
        cacheSessionIDs: [String]? = nil,
        profile: String? = nil
    ) {
        let persistedIDs = cacheSessionIDs ?? sessionIDs
        // The notified conversation's own namespace: the live session on
        // screen is not necessarily the conversation the push named, and
        // the later open/eviction of the named conversation must find the
        // card under the same key it was recorded under.
        // A Bot Chat's card names its bot's namespace outright.
        let recordProfile = profile ?? presentationProfile(for: persistedIDs.first ?? activeSessionId)
        switch decision {
        case let .approval(sessionKey, description, choices):
            // Compare trimmed on both sides: the payload parser trims the
            // session key, but the routed ids arrive as the notification
            // delivered them.
            let knownKeys = sessionIDs.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard knownKeys.contains(sessionKey) else { return }
            let activity = ApprovalActivity(
                sessionId: sessionKey,
                command: "",
                description: description,
                choices: choices,
                allowPermanent: false,
                smartDenied: false,
                status: .pending,
                choice: nil,
                error: nil
            )
            let message = ChatMessage(
                id: "approval-\(sessionKey)",
                role: .approval,
                content: description,
                timestamp: Self.localTimestamp(),
                approval: activity
            )
            sessionPresentationCache.recordPendingDecision(
                message,
                profile: recordProfile,
                sessionIDs: persistedIDs
            )
        case let .clarify(requestId, question, choices):
            // Relay-delivered clarify: the plugin middleware minted this id and
            // is polling the relay, so the standard card renders with working
            // buttons routed through respondToRelayClarify.
            let activity = ClarifyActivity(
                requestId: requestId,
                question: question,
                choices: choices.map { ClarifyChoice(label: $0, value: $0) },
                status: .pending,
                answer: nil,
                error: nil
            )
            let message = ChatMessage(
                id: "clarify-\(requestId)",
                role: .clarify,
                content: activity.displayQuestion,
                timestamp: Self.localTimestamp(),
                clarify: activity
            )
            sessionPresentationCache.recordPendingDecision(
                message,
                profile: recordProfile,
                sessionIDs: persistedIDs
            )
        case let .clarifyBatch(requestId, questions):
            // Batch relay decision (current notifier): the SAME batch
            // ClarifyActivity/ClarifyCard model as native clarifies — the
            // transport is the only difference.
            let activity = ClarifyActivity(requestId: requestId, questions: questions)
            let message = ChatMessage(
                id: "clarify-\(requestId)",
                role: .clarify,
                content: activity.displayQuestion,
                timestamp: Self.localTimestamp(),
                clarify: activity
            )
            sessionPresentationCache.recordPendingDecision(
                message,
                profile: recordProfile,
                sessionIDs: persistedIDs
            )
        }
    }

    func notificationOpenAttemptIsCurrent(
        id: UUID,
        transitionGeneration: UInt64
    ) -> Bool {
        let current = activeNotificationOpenAttemptID == id
            && chatViewportTransitionIsCurrent(generation: transitionGeneration)
        if !current {
            HermesCallTrace.shared.note(
                "Chat open superseded (different open: \(activeNotificationOpenAttemptID != id), newer chat open: \(!chatViewportTransitionIsCurrent(generation: transitionGeneration)))"
            )
        }
        return current
    }

    /// A new tap's route starts: a failure an earlier tap's route held is
    /// not this one's, even when both name the same chat.
    func forgetNotificationRouteFailure() {
        notificationRouteFailure = nil
    }

    /// The route has no attempt left: say why the last one failed, if it had
    /// anything to say. A retry that opened the chat cleared it already, and
    /// a failure another tap's route left behind is not this route's to say.
    /// A chat the user opened since the route's latest attempt (a newer
    /// viewport transition) is not the route's: the words would read as
    /// that chat's failure, so they go unsaid.
    func publishNotificationRouteFailure(for target: ConduitNotificationTarget) {
        guard let failure = notificationRouteFailure, failure.target == target else { return }
        notificationRouteFailure = nil
        guard chatViewportTransitionIsCurrent(generation: failure.transition),
              groupRoomEpoch == failure.roomEpoch else { return }
        chatSyncErrorMessage = failure.message
        // Behind a room too: it reaches the line when the room closes back
        // to the chat, still the open's failure.
        chatOpenFailureShown = failure.message
        chatOpenFailureSessionIDs = failure.sessionIDs
    }

    /// The route ended somewhere that explained itself (`unverified`'s own
    /// message): an earlier attempt's failure is older news than that, and
    /// saying both would leave the newer explanation under an older one.
    func discardNotificationRouteFailure(for target: ConduitNotificationTarget) {
        guard let failure = notificationRouteFailure, failure.target == target else { return }
        notificationRouteFailure = nil
    }

    /// A tapped push's or chat link's open attempt begins: it owns the
    /// open from here (a newer tap's replaces it) and the chat viewport's
    /// transition, which a far Bot Chat's open in place lends its open too.
    func beginNotificationOpenAttempt(for target: ConduitNotificationTarget) -> (id: UUID, transition: UInt64) {
        let id = UUID()
        activeNotificationOpenAttemptID = id
        isOpeningNotificationSession = true
        notificationReplyLandingIDs = Self.replyLandingIDs(for: target)
        // Whether the held failure's screen still showed as this attempt began:
        // a chat the user opened since makes it no longer the route's to say.
        let heldFailureWasCurrent = notificationRouteFailure.map {
            chatViewportTransitionIsCurrent(generation: $0.transition)
        } ?? false
        let transitionGeneration = beginExplicitChatViewportTransition()
        // The chat it opens, by the ids the push or link gives: the chat
        // view hides another until it's replaced, and Back stands it down
        // (issue 4354). Not a room's (no chat view), nor a call's, which
        // opens its chat for the call whatever the screen does.
        if target.roomID == nil, target.call == nil {
            let ids = Set([target.sessionId, target.durableSessionID].compactMap { $0 }.filter { !$0.isEmpty })
            if !ids.isEmpty {
                noteChatScreenOpening(.chat(ids), generation: transitionGeneration, dashboardID: target.dashboardID)
            }
        }
        notificationOpenAttemptStart = (id, chatNavigationGeneration)
        noteNotificationRouteAttempt(for: target, transition: transitionGeneration, heldWasCurrent: heldFailureWasCurrent)
        return (id, transitionGeneration)
    }

    /// The attempt `beginNotificationOpenAttempt` began ends.
    func endNotificationOpenAttempt(id: UUID, transitionGeneration: UInt64) {
        // Ends with no transcript of its own laid out (a profile switch
        // it lent the transition to marks a replacement but replaces no
        // transcript): the viewport is released, not left frozen.
        finishChatViewportTransitionIfNoTranscriptReplacement(generation: transitionGeneration)
        // A route whose chat didn't open shows the chat its switch put up.
        releaseChatScreenOpeningHeldThroughSwitch(generation: transitionGeneration)
        finishNotificationOpenAttempt(id: id)
    }

    private func finishNotificationOpenAttempt(id: UUID) {
        guard activeNotificationOpenAttemptID == id else { return }
        activeNotificationOpenAttemptID = nil
        if notificationOpenAttemptStart?.id == id { notificationOpenAttemptStart = nil }
        isOpeningNotificationSession = false
        notificationReplyLandingIDs = []
    }

    /// The chat a reply push names, by each id it gives: tapping it opens
    /// that chat at the reply (issue 4225). Other pushes land as any open.
    static func replyLandingIDs(for target: ConduitNotificationTarget) -> Set<String> {
        guard target.type == "response.ready", target.roomID == nil, !target.isChatLink else { return [] }
        return Set([target.sessionId, target.durableSessionID].compactMap(ChatScrollIdentityNormalization.sessionID))
    }

    /// Whether the open of `sessionId` (listed as `row`) is a tapped reply
    /// push's, so it lands at the reply.
    func opensAtPushedReply(_ sessionId: String, row: SessionSummary?) -> Bool {
        let landing = isOpeningNotificationSession ? notificationReplyLandingIDs : farNotificationReplyLandingIDs
        guard !landing.isEmpty else { return false }
        var raw: [String?] = [sessionId]
        if let row {
            raw.append(row.id)
            raw.append(contentsOf: row.alternateIds)
            raw.append(row.storedSessionId)
            // A compressed chat's push names its first session.
            raw.append(row.lineageRootId)
        }
        let ids = Set(raw.compactMap(ChatScrollIdentityNormalization.sessionID))
        return !ids.isDisjoint(with: landing)
    }

    /// A tapped notification's chat shows as the tap comes in: its saved
    /// copy (or its title while it opens) over the chat that was on screen,
    /// and the chat screen pushed over the list, as a tap on its Chats row
    /// shows it. The route still waits for Hermes, then checks where the
    /// push goes and opens it (`openNotificationTargetOutcome`), and that
    /// open keeps this copy up until the chat's own rows land. Before, the
    /// chat on screen (or the list) stayed up through the reconnect and the
    /// route's checks, a second or more after a return and the whole sign-in
    /// on a cold launch, which showed the last chat's copy meanwhile.
    /// Only a push for this dashboard and profile whose chat the list on
    /// hand shows as one ordinary chat: a Bot Chat, a room, Pulse, a call,
    /// another profile's or dashboard's chat go the route's way alone.
    func showNotificationChatWhileItOpens(_ target: ConduitNotificationTarget) {
        guard notificationChatShownEarly?.target != target,
              target.roomID == nil, target.call == nil, !target.isChatLink,
              !isVoiceCallInProgress, !isModalSheetPresented, activeRoomSurface == nil,
              let dashboardID = activeDashboardID else { return }
        guard case .route = NotificationDashboardOwnership.resolve(
            targetDashboardID: target.dashboardID,
            hasMalformedDashboardID: target.hasMalformedDashboardID,
            activeDashboardID: activeDashboardID,
            savedDashboardIDs: savedDashboardRegistry.dashboards.map(\.id),
            targetGatewayID: target.relayGatewayID,
            activeDashboardGatewayIDs: activeDashboardRelayGatewayIDs
        ) else { return }
        if let notified = target.profile, notificationProfileID(notified) != activeProfile { return }
        guard !notificationTargetIsBotChat(target),
              listOnHandShowsOrdinaryChat(for: target, savedList: true) else { return }
        // A far chat on screen sends as its own dashboard's: the copy would
        // take its words under that owner.
        guard farChat == nil else { return }
        let rows = listedRowsOnHand(for: target, savedList: true)
        guard Set(rows.map(\.durableKey)).count == 1, let row = rows.first else { return }
        var ids = Set(rows.flatMap(\.nestingIDs))
        ids.formUnion([target.sessionId, target.durableSessionID].compactMap { $0 }.filter { !$0.isEmpty })
        // Pulse's chat opens its screen instead.
        if let home = pulseHomeChat, ids.contains(home) { return }
        // The open chat (on screen or under the list): its own rows are up,
        // and the route lands it where it is.
        if let open = activeSessionId, ids.contains(open) { return }
        let profile = activeProfile
        let durableID = row.durableKey
        notificationChatShownEarly = NotificationChatShownEarly(target: target, sessionIDs: ids)
        // A chat still waiting in the saved list to open gives way to the
        // tap's, so the route's viewport transition finds no pick of its own
        // to clear and takes the tap's copy down with it.
        chatPickedFromSavedList = nil
        let snapshot = offlineChatPresentation.flatMap { $0.dashboardID == dashboardID && $0.profile == profile ? $0.snapshot : nil }
            ?? OfflineChatSnapshot(lastSessionID: nil, sessions: [], transcripts: [])
        let picked = OfflineChatPresentation.PickedChat(title: row.title, sessionIDs: ids, durableSessionID: durableID)
        offlineChatPresentation = OfflineChatPresentation(
            dashboardID: dashboardID,
            profile: profile,
            snapshot: snapshot,
            displayedTranscript: nil,
            picked: picked
        )
        dismissSidebarDrawer(opening: true)
        // Read off the main thread unless it's in memory; shown if the copy
        // put up for this tap is still the one on screen.
        offlineChatCache.readTranscript(durableID, dashboardID: dashboardID, profile: profile) { [weak self] saved in
            guard let self, let saved,
                  self.notificationChatShownEarly?.target == target,
                  let shown = self.offlineChatPresentation, shown.picked == picked, shown.displayedTranscript == nil,
                  shown.dashboardID == dashboardID, shown.profile == profile else { return }
            self.offlineChatPresentation = OfflineChatPresentation(
                dashboardID: dashboardID,
                profile: profile,
                snapshot: shown.snapshot,
                displayedTranscript: saved,
                picked: shown.picked
            )
            ResponsivenessSignposts.signposter.emitEvent("Saved rows shown")
        }
    }

    /// The tap whose chat showed early is no longer waiting (opened, given
    /// up, replaced by a newer tap): unless that chat is the one open now,
    /// its copy comes down, and the chat under it shows again.
    func releaseNotificationChatShownEarly(keeping target: ConduitNotificationTarget?) {
        guard let shown = notificationChatShownEarly, shown.target != target else { return }
        notificationChatShownEarly = nil
        guard let picked = offlineChatPresentation?.picked, picked.sessionIDs == shown.sessionIDs else { return }
        // Its open landed, or is still taking its copy's place: the open
        // takes the copy down once the chat's rows are in.
        if let open = activeSessionId, shown.sessionIDs.contains(open) { return }
        dismissOfflineChatPresentation()
    }

    /// Back from a tapped notification's chat shown early, its route not
    /// done: the tap is done with, as a route the user left is (issue
    /// 3587), rather than push the chat back once Hermes answers, and a
    /// Reply's words wait in that chat's draft.
    func standDownNotificationChatShownEarly() {
        guard let shown = notificationChatShownEarly else { return }
        let notifications = PushNotificationService.shared
        if notifications.pendingTarget == shown.target {
            if let reply = shown.target.reply { keepNotificationReply(reply, for: shown.target) }
            notifications.clearPendingTarget(shown.target)
        }
        releaseNotificationChatShownEarly(keeping: nil)
    }

    /// The rows of this profile's list on hand that are the push's chat, by
    /// any of their ids (the stored id, when the push names one). Empty
    /// when the list doesn't show it. With `savedList`, the saved list's
    /// rows too while it stands in for the live one (a launch, a return
    /// before the list is read).
    func listedRowsOnHand(for target: ConduitNotificationTarget, savedList: Bool = false) -> [SessionSummary] {
        let pushIDs = Set([target.sessionId, target.durableSessionID].compactMap {
            ChatScrollIdentityNormalization.sessionID($0)
        })
        guard !pushIDs.isEmpty else { return [] }
        var rows = (sessions + cronSessions).filter { sessionBelongsToProfile($0, profile: activeProfile) }
        if savedList, rows.isEmpty, let saved = savedChatListForActiveScope {
            rows = saved.list.sessions + saved.list.cronSessions
        }
        // A push naming its stored chat matches only rows of that chat: the
        // route opens that one, and a runtime id Hermes reused can list
        // another.
        let durable = ChatScrollIdentityNormalization.sessionID(target.durableSessionID)
        return rows.filter { row in
            let rowIDs = Set(row.nestingIDs.compactMap { ChatScrollIdentityNormalization.sessionID($0) })
            if let durable { return rowIDs.contains(durable) }
            return !rowIDs.isDisjoint(with: pushIDs)
        }
    }

    /// Whether the list on hand shows the push's chat, and only as an
    /// ordinary chat: no row of it is a Bot Chat by the roster, the bot
    /// registry or the reserved title.
    func listOnHandShowsOrdinaryChat(for target: ConduitNotificationTarget, savedList: Bool = false) -> Bool {
        let rows = listedRowsOnHand(for: target, savedList: savedList)
        guard !rows.isEmpty else { return false }
        // A runtime id alone could be one Hermes reused: only a row stored
        // under it vouches for the chat (the route's rule,
        // catalogListsStoredSession).
        if target.durableSessionID == nil,
           !Self.catalogListsStoredSession(target.sessionId, in: rows) { return false }
        let botOwned = botOwnedSessionIDs
        return !rows.contains { row in
            BotChatHygiene.isCanonicalBotChatRow(row, roster: botRoster)
                || BotChatHygiene.isBotOwnedRow(row, botOwnedSessionIDs: botOwned)
                || BotChatHygiene.isReservedCanonicalTitleRow(row)
        }
    }

    func notificationProfileID(_ notifiedProfile: String?, defaultName: String? = nil) -> String? {
        guard let notifiedProfile else { return nil }
        // Another combined dashboard names its default profile itself:
        // its caller passes that name, in its runtime's scope for the list.
        let defaultProfileName = defaultName ?? mainProfileNameInScope
        let normalized = notifiedProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        if normalized.caseInsensitiveCompare("default") == .orderedSame
            || normalized.caseInsensitiveCompare(defaultProfileName) == .orderedSame {
            return "default"
        }
        return profiles.first { $0.caseInsensitiveCompare(normalized) == .orderedSame } ?? normalized
    }
}

/// A tapped notification's chat put up before its route ran: the tap it
/// came from and every id its chat answers to.
struct NotificationChatShownEarly: Equatable {
    let target: ConduitNotificationTarget
    let sessionIDs: Set<String>
}

/// Set while a tap's route runs (`openNotificationTargetOutcome`), and in
/// the tasks it starts: the chats it opens are its own, not the user's
/// moves that stand it down (`chatNavigationGeneration`, issue 3587).
enum NotificationRouteScope {
    @TaskLocal static var running = false
}
