//
//  AppState+ShortcutSend.swift
//  Conduit
//
//  Binds the "Send to Hermes" Shortcuts action (SendToHermesIntent) to the
//  client in use. A run makes or resumes its own chat and talks to it over
//  the connection directly; when that chat is the one on screen, the text
//  goes through the composer so it shows and streams like a typed message.
//

import Combine
import Foundation

@MainActor
extension AppState {
    /// Whether no Hermes dashboard is signed in and able to connect in the
    /// background (no saved dashboards, or sitting on sign-in with no active
    /// connection attempt).
    var isSignedOutForBackgroundRun: Bool {
        savedDashboardRegistry.dashboards.isEmpty || (showLogin && !isConnecting && !isConnected)
    }

    func sendFromShortcut(_ request: ShortcutSendRequest, deadline: Date) async throws -> ShortcutSendOutcome {
        // Off screen, the run may reconnect on its own while it lasts (#2164).
        shortcutSendsRunning += 1
        defer { endShortcutSend() }
        releaseLaunchDashboardChoice(for: "a shortcut")
        if isSignedOutForBackgroundRun { throw ShortcutSendError.signInRequired }
        return try await ShortcutSender(backend: makeShortcutSendBackend(onlyOn: request.onlyOnDashboard)).send(request, deadline: deadline)
    }

    /// Connects for a run that may start with Conduit in the background or
    /// not running (a shortcut, a Pulse widget button), within the run's
    /// `deadline`; whether Hermes can be reached. The run holds
    /// `shortcutSendsRunning` meanwhile, so it may reconnect on its own.
    func connectForBackgroundRun(deadline: Date) async -> Bool {
        if isSignedOutForBackgroundRun { return false }
        // With Conduit in the background, iOS may have let the socket die
        // while it was suspended: a quiet one is checked first, as a call's
        // request is, and a dead one reconnects at once rather than at the
        // end of its backoff (#2164).
        publishOpenSocketOffScreen()
        await checkQuietTransportOffScreen()
        reconnectNowForWaitingVoice("Shortcut send waiting")
        // Leave time to send once connected, but always wait a moment for
        // the reconnect just started, within the run.
        let left = max(0, deadline.timeIntervalSinceNow)
        let wait = max(min(2, left), min(12, left - 8))
        guard await CarPlayVoiceCoordinator.awaitConnection(of: self, timeout: .seconds(wait)) else { return false }
        return client != nil
    }

    /// Connects again for a run whose step found the connection dropped
    /// (issue 2473). The socket's close reaches handleDisconnect a moment
    /// after the step failed: until then Conduit still reads as connected,
    /// and waiting on that would hand the step back the dead socket. The
    /// client's own gate is read, since `rpc` refuses a closed socket before
    /// the receive loop clears the client's connected flag.
    func reconnectForBackgroundRun(deadline: Date) async -> Bool {
        if isConnected, client?.canSend != true {
            await awaitConnectionDropped(timeout: .seconds(2))
        }
        return await connectForBackgroundRun(deadline: deadline)
    }

    /// With `dashboardID`, every chat it makes and every send stops with
    /// `chatOnAnotherDashboard` once that dashboard is no longer the active
    /// one, checked again after each wait before it picks the chat or sends.
    /// `surface` is what its sends tell Hermes they came from (#888).
    func makeShortcutSendBackend(onlyOn dashboardID: UUID? = nil, surface: TurnSurface = .shortcut) -> ShortcutSendBackend {
        // The error a failed composer try left, for the run to clear once
        // its retry lands.
        let failedTry = ShortcutFailedTry()
        let stayOnDashboard: @MainActor () throws -> Void = { [weak self] in
            guard let dashboardID else { return }
            guard self?.activeDashboardID == dashboardID else { throw ShortcutSendError.chatOnAnotherDashboard }
        }
        return ShortcutSendBackend(
            connect: { [weak self] deadline in
                await self?.connectForBackgroundRun(deadline: deadline) ?? false
            },
            reconnect: { [weak self] deadline in
                await self?.reconnectForBackgroundRun(deadline: deadline) ?? false
            },
            activeProfile: { [weak self] in self?.activeProfile ?? "default" },
            pickedChat: { [weak self] picked in
                guard let self, let client = self.client else { throw HermesError.notConnected }
                // Sending never switches dashboards: that's the app's to do on screen.
                guard picked.dashboardID == self.activeDashboardID else { throw ShortcutSendError.chatOnAnotherDashboard }
                let reference = picked.reference
                switch reference.kind {
                case .dashboard:
                    return VoiceThreadTarget(runtimeSessionID: reference.sessionID, storedSessionID: reference.sessionID,
                                             title: picked.title ?? "", profile: reference.scopeProfile)
                case .bot:
                    // The bot's chat now, as its Bots row opens it (a /new
                    // since the pick moved it), never a new one.
                    guard let botName = reference.botName else { throw ShortcutSendError.chatUnavailable }
                    let isPicked = { (bot: BotProfile) in bot.name == botName && !bot.isHiddenByMeta }
                    // Right after connecting the bot list may not have loaded
                    // yet (or was cleared with saved chats): ask for the
                    // current one before calling the bot gone.
                    if !self.shownBotRoster.contains(where: isPicked) { await self.refreshBotRoster() }
                    guard let bot = self.shownBotRoster.first(where: isPicked) else {
                        // A read the connection dropped under says nothing
                        // about the bot: the run waits out the drop (issue 2473),
                        // also in the moment before the close reaches
                        // handleDisconnect, when the socket already refuses
                        // or has already been let go of (issue 2496). A
                        // client that never connected isn't a drop.
                        if !self.isConnected || self.client.map({ ($0.isConnected && !$0.canSend) || $0.hasDropped }) == true {
                            throw HermesError.notConnected
                        }
                        throw ShortcutSendError.chatUnavailable
                    }
                    let rows = try await self.botChatLookupRows(client, profile: bot.name)
                    let resumeID: String
                    switch BotChatResolver.resolve(rows: rows, rosterCanonicalID: bot.canonicalSessionID) {
                    case .success(.openExisting(_, let id)): resumeID = id
                    // The lookup came back empty for a chat the roster names:
                    // not proof it's gone.
                    case .failure(.unconfirmedAbsence): throw ShortcutSendError.chatUnconfirmed
                    default: throw ShortcutSendError.chatUnavailable
                    }
                    return VoiceThreadTarget(runtimeSessionID: resumeID, storedSessionID: resumeID,
                                             title: bot.displayLabel, profile: bot.name)
                }
            },
            createChat: { [weak self] profile, title in
                try stayOnDashboard()
                guard let self, let client = self.client else { throw HermesError.notConnected }
                let inUse = self.profilesMatch(profile, self.activeProfile)
                // As a chat started from the composer: the profile's default
                // model, not the open chat's (#916).
                let created = try await client.createSession(inProfile: inUse ? nil : profile)
                try stayOnDashboard()
                if let returned = created.profile, !self.profilesMatch(returned, profile) {
                    throw HermesError.invalidResponse
                }
                try? await client.setSessionTitle(created.sessionId, title: title, profile: inUse ? nil : profile)
                return VoiceThreadTarget(runtimeSessionID: created.sessionId, storedSessionID: created.storedSessionId,
                                         title: title, profile: profile)
            },
            resumeChat: { [weak self] chat in
                guard let self else { throw HermesError.notConnected }
                return try await self.liveVoiceThreadRuntime(self.scopedShortcutChat(chat))
            },
            reopenChat: { [weak self] chat in
                guard let self else { throw HermesError.notConnected }
                return try await self.reopenVoiceThreadRuntime(self.scopedShortcutChat(chat))
            },
            submit: { [weak self] chat, runtimeID, text in
                try stayOnDashboard()
                guard let self, self.client != nil else { throw HermesError.notConnected }
                let scoped = self.scopedShortcutChat(chat)
                // Shortcut text is literal: "/…" never runs a composer command.
                if self.isOpenChat(scoped), self.activeSessionId == runtimeID,
                   !self.isBusy, Self.parseSlashCommand(text) == nil {
                    // Right after a cold launch the open chat's id is the one
                    // from before, until the chat's own resume. The composer
                    // only gets a runtime Hermes still has: a dead one would
                    // leave a failed send on screen and the text back in the
                    // composer. The run reopens the chat and sends again.
                    guard await self.voiceThreadRuntimeIsLive(runtimeID, profile: scoped.profile) else {
                        throw RpcError(code: 4001, message: "session not found")
                    }
                    try stayOnDashboard()
                    // The check waited: a chat opened meanwhile never takes this
                    // text in its composer. Hermes takes it below instead.
                    if self.isOpenChat(scoped), self.activeSessionId == runtimeID, !self.isBusy {
                        // A turn the composer finds running is never steered or
                        // interrupted from here: it declines and the gateway queues.
                        self.submissionTurnSurface = (text, surface)
                        defer { self.submissionTurnSurface = nil }
                        // Whether the composer wrote the error, even one reading
                        // the same as a banner already on screen.
                        var wroteError = false
                        let errorWrites = self.$errorMessage.dropFirst().sink { wroteError = $0 != nil }
                        let sent = await self.submitComposer(text: text, onBusy: {})
                        errorWrites.cancel()
                        if sent {
                            // Admitted behind a turn a restart cut off: no reply
                            // comes until the chat's card is answered.
                            if self.client?.chatIsHeldByLostTurn(runtimeID) == true { return .queued }
                            return .accepted
                        }
                        // A runtime that died after the check (or a check that
                        // couldn't read): the composer showed "Failed to send".
                        if wroteError, let error = self.errorMessage { failedTry.error = error }
                    }
                }
                // Off screen, a turn running there, or a composer that couldn't
                // take it (still synchronizing): Hermes takes it, queues it or
                // joins the turn running.
                // A run that has left the dashboard reports no turn surface.
                try stayOnDashboard()
                let reportedOn = self.activeDashboardID
                await self.reportTurnSurface(surface, runtimeSessionID: runtimeID, text: text)?.value
                do {
                    try stayOnDashboard()
                    return try await self.sendShortcutPrompt(runtimeID, text: text)
                } catch {
                    // A run that has left the dashboard discards nothing either.
                    self.discardTurnSurface(runtimeSessionID: runtimeID, text: text, after: error, reportedOn: reportedOn)
                    throw error
                }
            },
            liveSessions: { [weak self] profile in
                guard let self, let client = self.client else { throw HermesError.notConnected }
                return try await client.activeSessions(inProfile: self.profilesMatch(profile, self.activeProfile) ? nil : profile)
            },
            latestReply: { [weak self] chat in
                guard let self,
                      let latest = await self.latestLiveVoiceThreadReplyMessage(self.scopedShortcutChat(chat)) else { return nil }
                return ShortcutReply(text: latest.message.content, rowID: latest.message.rowId,
                                     openChatID: latest.inOpenChat ? latest.message.id : nil,
                                     prompt: latest.prompt)
            },
            retryLanded: { [weak self] in
                // The text went in after all: the failed try's error goes.
                guard let self, let error = failedTry.error else { return }
                failedTry.error = nil
                if self.errorMessage == error { self.errorMessage = nil }
            }
        )
    }

    /// The chat as the live-chat helpers expect it: no profile when it lives
    /// in the profile in use.
    private func scopedShortcutChat(_ chat: VoiceThreadTarget) -> VoiceThreadTarget {
        var scoped = chat
        if let profile = chat.profile, profilesMatch(profile, activeProfile) { scoped.profile = nil }
        return scoped
    }
}

/// The "Failed to send" a run's first composer try left on screen.
@MainActor
private final class ShortcutFailedTry {
    var error: String?
}
