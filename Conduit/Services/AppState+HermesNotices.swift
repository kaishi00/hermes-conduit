import Foundation

extension AppState {
    /// A notice Hermes shows (`notification.show`, issue 4222) for the chat
    /// on screen, or naming no chat while one is open: a muted row where it
    /// arrived, after a thinking step under way settles (the order slash
    /// command output keeps), or the row with its key updated in place.
    /// Saved for the chat as its own notes are, since Hermes never stores
    /// it; never sent to the agent. A notice for a chat not on screen isn't
    /// shown.
    func applyHermesNotice(_ notice: HermesNotice, sessionId: String) {
        // One naming no chat is the screen's dashboard's only.
        guard let active = activeSessionId, !active.isEmpty,
              sessionId.isEmpty ? chatOnScreenIsInScope : eventBelongsToActiveSession(sessionId) else { return }
        let chat = reviewRecordSessionID(eventSessionId: active)
        let id = Self.noticeRowID(notice, chat: chat)
        let dashboardID = activeDashboardID
        let bot = ChatResumeStore.rpcProfileName(botChatCopyOwner(openAs: active))
        // A keyed notice may already be stored under an earlier runtime ID.
        // Prefer its durable row when both are present, preserving placement.
        let chats = noticeChatIDs([chat, active])
        let aliases = notice.key.map { key in
            Set(chats.map { HermesNotice.rowID(forKey: key, chat: $0) }).subtracting([id])
        } ?? []
        let oldRecords = aliases.isEmpty ? [] : localNotes(where: {
            aliases.contains($0.id) && chats.contains($0.sessionId) && $0.profile == activeProfile
                && $0.matchesNoticeOwner(bot) && localNoteBelongsToDashboard($0, dashboardID: dashboardID)
        })
        let migrates = !oldRecords.isEmpty || (!aliases.isEmpty && messages.contains { aliases.contains($0.id) })
        let timestamp: String
        if let index = messages.firstIndex(where: { $0.id == id }) ?? messages.firstIndex(where: { aliases.contains($0.id) }) {
            var row = messages[index].withID(id)
            timestamp = row.timestamp
            row.content = notice.text
            row.rawContent = notice.detail
            row.displayKind = notice.displayKind
            messages[index] = row
        } else {
            settleReasoningSegmentIntoTranscript()
            timestamp = Self.reviewTimestampFormatter.string(from: Date())
            messages.append(ChatMessage(id: id, role: .system, content: notice.text, rawContent: notice.detail,
                                        timestamp: timestamp, author: nil, displayKind: notice.displayKind))
        }
        if migrates {
            messages.removeAll { aliases.contains($0.id) }
            removeStoredLocalNotes(oldRecords)
        }
        cacheMessagePresentation()
        persistLocalNote(LocalChatNoteRecord(
            id: id,
            profile: activeProfile,
            sessionId: chat,
            timestamp: timestamp,
            content: notice.text,
            displayKind: notice.displayKind,
            detail: notice.detail,
            dashboardID: dashboardID, noticeBot: bot
        ))
        // Keep the chat's saved offline copy current, as removing a note
        // does: a drop after this notice doesn't leave the older copy behind
        // (issue 4299).
        recordOfflineChatCopy()
        keepBotChatCopy()
        // A notice migrated from a runtime id also leaves its old row id in
        // any saved copy from before this update.
        if let dashboardID, migrates {
            removeRowsFromSavedCopies(
                ids: aliases,
                replacement: messages.first { $0.id == id },
                identities: chats,
                dashboardID: dashboardID,
                profile: activeProfile, bot: bot
            )
        }
    }

    /// `notification.clear`: the notice under `key` is over (the agent
    /// started, credit access came back), so its row goes, from the chat on
    /// screen and from the chat it named, or from every chat of this
    /// dashboard once the account recovered. A clear only takes saved
    /// notices belonging to the dashboard it came through, and never
    /// touches a far chat that dashboard doesn't show (issue 4299).
    func clearHermesNotice(key: String, sessionId: String, everyChat: Bool = false) {
        let dashboardID = activeDashboardID
        let active = activeSessionId.flatMap { $0.isEmpty ? nil : $0 }
        let activeApplies: Bool = {
            guard active != nil else { return false }
            if everyChat { return chatOnScreenIsInScope }
            return sessionId.isEmpty ? chatOnScreenIsInScope : eventBelongsToActiveSession(sessionId)
        }()
        let activeChats: Set<String> = {
            guard activeApplies, let active else { return [] }
            return noticeChatIDs([reviewRecordSessionID(eventSessionId: active), active])
        }()
        var requestedChats: Set<String> = []
        if !sessionId.isEmpty { requestedChats.formUnion(noticeChatIDs([sessionId])) }
        if !everyChat { requestedChats.formUnion(activeChats) }
        let session = activeApplies ? active : sessionId
        let bot = session.flatMap { ChatResumeStore.rpcProfileName(botChatCopyOwner(openAs: $0)) }
        let candidates = localNotes(where: { record in
            guard record.id == HermesNotice.rowID(forKey: key, chat: record.sessionId),
                  localNoteBelongsToDashboard(record, dashboardID: dashboardID) else { return false }
            guard !everyChat else { return true }
            return record.profile == activeProfile && noticeChatMatches(record.sessionId, requested: requestedChats)
        })
        // The wire clear has no bot field. Two copied bots can have the
        // very same session/key. A later registry mapping alone cannot
        // choose between them when neither chat is being viewed.
        if !everyChat, !activeApplies, Set(candidates.filter { $0.dashboardID != nil }.map(\.noticeBot)).count > 1 { return }
        let records = candidates.filter { everyChat || $0.matchesNoticeOwner(bot) }
        var ids = Set(records.map(\.id))
        for chat in activeChats {
            let rowID = HermesNotice.rowID(forKey: key, chat: chat)
            if messages.contains(where: { $0.id == rowID }) { ids.insert(rowID) }
        }
        let shownIDs = Set(activeChats.map { HermesNotice.rowID(forKey: key, chat: $0) })
        for id in ids {
            removeLocalNote(id: id, dashboardID: dashboardID,
                            mutatesShownChat: chatOnScreenIsInScope && shownIDs.contains(id),
                            bot: bot, everyChat: everyChat, selected: records.filter { $0.id == id })
        }
    }

    /// Every id a notice's chat answers to: its own id, the runtime and
    /// confirmed durable ids, and its row's ids (issue 4299).
    private func noticeChatIDs(_ seeds: [String?]) -> Set<String> {
        var ids: Set<String> = []
        for seed in seeds {
            guard let normalized = ChatScrollIdentityNormalization.sessionID(seed) else { continue }
            ids.insert(normalized)
            for id in chatOwnSessionIDs(for: normalized) {
                if let value = ChatScrollIdentityNormalization.sessionID(id) { ids.insert(value) }
            }
            if let durable = ChatScrollIdentityNormalization.sessionID(
                confirmedDurableSessionID(forRuntime: normalized)
            ) {
                ids.insert(durable)
                for id in chatOwnSessionIDs(for: durable) {
                    if let value = ChatScrollIdentityNormalization.sessionID(id) { ids.insert(value) }
                }
            }
        }
        return ids
    }

    /// Whether a notice's saved chat id is one of the clear's chats, through
    /// the chat's runtime-to-durable mapping too (issue 4299).
    private func noticeChatMatches(_ chat: String, requested: Set<String>) -> Bool {
        guard let normalized = ChatScrollIdentityNormalization.sessionID(chat) else { return false }
        if requested.contains(normalized) { return true }
        if let durable = ChatScrollIdentityNormalization.sessionID(
            confirmedDurableSessionID(forRuntime: normalized)
        ), requested.contains(durable) {
            return true
        }
        return false
    }

    /// One row per key in each chat; a notice with no key is a row of its own.
    static func noticeRowID(_ notice: HermesNotice, chat: String) -> String {
        if let key = notice.key { return HermesNotice.rowID(forKey: key, chat: chat) }
        return "slash-notice-\(notice.id ?? UUID().uuidString)"
    }
}
