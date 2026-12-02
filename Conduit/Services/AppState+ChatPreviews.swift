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
    func refreshLatestPreviewsIfNeeded() async {
        let profile = activeProfile
        let asking = chatLatestPreviews.needing(activeProfileSessions, profile: profile).prefix(ChatLatestPreviews.batch)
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
        if let entry = chatLatestPreviews.entries[bot.name]?[key], entry.count == nil, entry.activity == ask.activity { return }
        // A read for an earlier move may still be out: this one waits for it
        // rather than being dropped, so the row doesn't keep the older line.
        // The row's task ends it when the row goes or the Bot Chat moves again.
        while !Task.isCancelled {
            if await askLatestPreviews([key: ask], profile: bot.name, flight: "bot\u{1F}\(bot.name)") { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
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

    /// One read of `asked` (stored chat id → the row as listed) from
    /// `profile`'s chats; `flight` keeps one read of each kind at a time.
    /// False only when another read of the same kind was still out.
    @discardableResult
    private func askLatestPreviews(_ asked: [String: ChatLatestPreviews.Ask], profile: String, flight: String) async -> Bool {
        guard !asked.isEmpty, isSceneActive, let bridge = dashboardTicketBridge else { return true }
        guard case .reported(_, let capabilities) = notifierPlugin.state, capabilities.contains("latest-preview") else { return true }
        guard !latestPreviewsInFlight.contains(flight) else { return false }
        // After a failed read, wait a desktop-views interval before the next.
        if let failed = latestPreviewsFailedAt[profile], Date().timeIntervalSince(failed) < Self.desktopViewsInterval { return true }
        latestPreviewsInFlight.insert(flight)
        defer { latestPreviewsInFlight.remove(flight) }
        let path = DashboardPath.withProfile(
            "/api/plugins/conduit_push/sessions/latest-preview", profile: profile,
            parameter: notifierPlugin.dashboardProfileParameter)
        let response: [String: Any]
        do {
            response = try await bridge.requestJSON(path: path, method: "POST", body: ["ids": Array(asked.keys)])
        } catch {
            latestPreviewsFailedAt[profile] = Date()
            if latestPreviewsFailureLogged.insert(profile).inserted {
                sessionCatalogLog.debug("Latest preview read failed: \(LogRedaction.describing(error), privacy: .public)")
            }
            return true
        }
        guard bridge === dashboardTicketBridge,
              let values = ChatLatestPreviews.values(from: response, asked: asked)
        else {
            latestPreviewsFailedAt[profile] = Date()
            return true
        }
        latestPreviewsFailedAt[profile] = nil
        latestPreviewsFailureLogged.remove(profile)
        var next = chatLatestPreviews
        next.record(values, asked: asked, profile: profile)
        if next != chatLatestPreviews { chatLatestPreviews = next }
        return true
    }

    /// The row's newest message as its preview line, or nil to keep
    /// Hermes' first prompt: another profile's row in All, another combined
    /// dashboard's, or one the host hasn't answered for.
    func latestPreviewLine(for session: SessionSummary) -> String? {
        guard session.combinedDashboardID == nil, !isOtherProfileRow(session),
              let entry = chatLatestPreviews.shown(for: session, profile: activeProfile) else { return nil }
        return Self.latestPreviewLine(entry)
    }

    /// An answer as a preview line: plain text, "You: …" for the user's own
    /// message; nil when nothing is left to show.
    static func latestPreviewLine(_ entry: ChatLatestPreviews.Entry) -> String? {
        let plain = PreviewText.plain(entry.text)
        guard !plain.isEmpty else { return nil }
        return entry.fromUser ? AppLocalization.string("You: \(plain)") : plain
    }
}
