//
//  AppState+ChatPreviews.swift
//  Conduit
//
//  The Chats list's second line shows each chat's newest message, the bot's
//  last reply or the user's own, rather than its first prompt (issue 3717).
//

import Foundation

extension AppState {
    /// Asks the host for the newest shown message of each listed chat that
    /// moved since it was last asked about (notifier plugin 0.221+), from
    /// the Chats list's live-status poll. A host without the route keeps
    /// Hermes' first prompt on the rows.
    /// All's rows from other profiles are read from their own profile, and
    /// another combined dashboard's rows through its kept connection, on
    /// its own runtime, so every row reads its newest message (#3720's
    /// gap, Eric 2026-12-17 "remove the remaining dashboard switches").
    func refreshLatestPreviewsIfNeeded() async {
        let profile = activeProfile
        await refreshLatestPreviews(of: activeProfileSessions, profile: profile)
        if isAllProfilesChatsOn {
            let others = Dictionary(grouping: chatListSessions.filter(isOtherProfileRow), by: rowProfile)
            for (other, rows) in others.sorted(by: { $0.key < $1.key }) {
                await refreshLatestPreviews(of: rows, profile: other)
            }
        }
        guard actingOnRuntimeOnScreen else { return }
        for (id, chats) in combinedDashboardChats.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard id != dashboardIDOnScreen, isInCombinedGroup(id),
                  let kept = keptDashboardRuntimes[id], kept.client.isConnected else { continue }
            let byProfile = Dictionary(grouping: chats.sessions) { $0.profile ?? "default" }
            ensureKeptPluginReport(for: id)
            let before = kept.runtime.chatLatestPreviews
            await actAcrossAwaits(onRuntime: kept.runtime) {
                for (farProfile, rows) in byProfile.sorted(by: { $0.key < $1.key }) {
                    await refreshLatestPreviews(of: rows, profile: farProfile)
                }
            }
            // Its runtime's changes don't publish as the screen's do: the
            // list draws its rows' new lines from here.
            if kept.runtime.chatLatestPreviews != before { objectWillChange.send() }
        }
    }

    /// One profile's rows that moved since they were last asked about, on
    /// the runtime in scope.
    private func refreshLatestPreviews(of sessions: [SessionSummary], profile: String) async {
        let asking = chatLatestPreviews.needing(sessions, profile: profile).prefix(ChatLatestPreviews.batch)
        var asked: [String: ChatLatestPreviews.Ask] = [:]
        for session in asking {
            asked[ChatLatestPreviews.key(for: session)] = .init(count: session.messageCount, activity: session.lastActivityAt)
        }
        await askLatestPreviews(asked, profile: profile, flight: profile)
    }

    /// The Bots list's row for `bot` shows its Bot Chat's newest message
    /// the same way, read from the bot's own profile when its Bot Chat
    /// moved since.
    func refreshBotChatLatestPreview(_ bot: BotProfile) async {
        guard let session = bot.canonicalSession else { return }
        let key = session.resolvedID ?? session.id
        let ask = ChatLatestPreviews.Ask(count: nil, activity: session.lastActive)
        // A read for an earlier move may still be out: this one waits for it
        // rather than being dropped, so the row doesn't keep the older line.
        // A read that wasn't made (no route reported yet, the app in the
        // background, a failure just before) is tried again a desktop-views
        // interval later, since the row has no poll of its own. The row's
        // task ends it when the row goes or the Bot Chat moves again.
        while !Task.isCancelled {
            // Answered already, by this row's last read or another of the same move.
            if let entry = chatLatestPreviews.entries[bot.name]?[key], entry.count == nil, entry.activity == ask.activity { return }
            switch await askLatestPreviews([key: ask], profile: bot.name, flight: "bot\u{1F}\(bot.name)") {
            case .answered:
                return
            case .busy:
                try? await Task.sleep(nanoseconds: 500_000_000)
            case .notRead:
                try? await Task.sleep(nanoseconds: UInt64(Self.desktopViewsInterval * 1_000_000_000))
            }
        }
    }

    /// The Bot Chat's newest message for the Bots list's row, or nil to
    /// keep the row's own subtitle.
    func botChatLatestPreviewLine(_ bot: BotProfile) -> String? {
        guard let session = bot.canonicalSession,
              let entry = chatLatestPreviews.entries[bot.name]?[session.resolvedID ?? session.id],
              !entry.text.isEmpty else { return nil }
        return Self.latestPreviewLine(entry)
    }

    /// How a latest-preview read went.
    enum LatestPreviewRead {
        /// The host answered and the answer was kept.
        case answered
        /// Another read of the same kind was still out.
        case busy
        /// No read was made or it failed: no route reported, the app in the
        /// background, a recent failure, or a bad answer.
        case notRead
    }

    /// One read of `asked` (stored chat id → the row as listed) from
    /// `profile`'s chats; `flight` keeps one read of each kind at a time.
    @discardableResult
    private func askLatestPreviews(_ asked: [String: ChatLatestPreviews.Ask], profile: String, flight: String) async -> LatestPreviewRead {
        guard !asked.isEmpty else { return .answered }
        guard isSceneActive, let bridge = dashboardTicketBridge else { return .notRead }
        guard case .reported(_, let capabilities) = notifierPlugin.state, capabilities.contains("latest-preview") else { return .notRead }
        guard !latestPreviewsInFlight.contains(flight) else { return .busy }
        // After a failed read, wait a desktop-views interval before the next
        // of that kind: a failing Bot Chat row doesn't hold back the Chats list.
        if let failed = latestPreviewsFailedAt[flight], Date().timeIntervalSince(failed) < Self.desktopViewsInterval { return .notRead }
        latestPreviewsInFlight.insert(flight)
        defer { latestPreviewsInFlight.remove(flight) }
        let path = DashboardPath.withProfile(
            "/api/plugins/conduit_push/sessions/latest-preview", profile: profile,
            parameter: notifierPlugin.dashboardProfileParameter)
        let response: [String: Any]
        do {
            response = try await bridge.requestJSON(path: path, method: "POST", body: ["ids": Array(asked.keys)])
        } catch {
            // A read its row's task gave up on (the Bot Chat moved, the row
            // went) didn't fail: the read that replaces it goes straight out.
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return .notRead }
            latestPreviewsFailedAt[flight] = Date()
            if latestPreviewsFailureLogged.insert(flight).inserted {
                sessionCatalogLog.debug("Latest preview read failed: \(LogRedaction.describing(error), privacy: .public)")
            }
            return .notRead
        }
        guard bridge === dashboardTicketBridge,
              let values = ChatLatestPreviews.values(from: response, asked: asked)
        else {
            latestPreviewsFailedAt[flight] = Date()
            return .notRead
        }
        latestPreviewsFailedAt[flight] = nil
        latestPreviewsFailureLogged.remove(flight)
        var next = chatLatestPreviews
        next.record(values, asked: asked, profile: profile)
        if next != chatLatestPreviews { chatLatestPreviews = next }
        return .answered
    }

    /// The row's newest message as its preview line, or nil to keep
    /// Hermes' first prompt: one the host hasn't answered for. Another
    /// profile's row in All reads its own profile's answer, and another
    /// combined dashboard's its kept runtime's (none once it's let go).
    func latestPreviewLine(for session: SessionSummary) -> String? {
        let entry: ChatLatestPreviews.Entry?
        if let far = session.combinedDashboardID {
            entry = keptDashboardRuntimes[far]?.runtime.chatLatestPreviews.shown(for: session, profile: session.profile ?? "default")
        } else {
            entry = chatLatestPreviews.shown(for: session, profile: rowProfile(session))
        }
        return entry.flatMap(Self.latestPreviewLine)
    }

    /// An answer as a preview line: plain text, "You: …" for the user's own
    /// message; nil when nothing is left to show.
    static func latestPreviewLine(_ entry: ChatLatestPreviews.Entry) -> String? {
        let plain = PreviewText.plain(entry.fromUser ? VoicePromptText.line(entry.text) : SilenceMarkers.shown(entry.text))
        guard !plain.isEmpty else { return nil }
        return entry.fromUser ? AppLocalization.string("You: \(plain)") : plain
    }
}
