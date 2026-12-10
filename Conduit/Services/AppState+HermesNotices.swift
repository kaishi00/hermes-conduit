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
        guard let active = activeSessionId, !active.isEmpty,
              sessionId.isEmpty || eventBelongsToActiveSession(sessionId) else { return }
        let chat = reviewRecordSessionID(eventSessionId: active)
        let id = Self.noticeRowID(notice, chat: chat)
        let timestamp: String
        if let index = messages.firstIndex(where: { $0.id == id }) {
            var row = messages[index]
            timestamp = row.timestamp
            row.content = notice.text
            row.rawContent = notice.detail
            row.displayKind = notice.displayKind
            messages[index] = row
        } else {
            settleReasoningSegmentIntoTranscript()
            timestamp = Self.reviewTimestampFormatter.string(from: Date())
            messages.append(ChatMessage(
                id: id,
                role: .system,
                content: notice.text,
                rawContent: notice.detail,
                timestamp: timestamp,
                author: nil,
                displayKind: notice.displayKind
            ))
        }
        cacheMessagePresentation()
        persistLocalNote(LocalChatNoteRecord(
            id: id,
            profile: activeProfile,
            sessionId: chat,
            timestamp: timestamp,
            content: notice.text,
            displayKind: notice.displayKind,
            detail: notice.detail
        ))
    }

    /// `notification.clear`: the notice under `key` is over (the agent
    /// started, credit access came back), so its row goes, from the chat on
    /// screen and from the chat it named, or from every chat once the
    /// account recovered.
    func clearHermesNotice(key: String, sessionId: String, everyChat: Bool = false) {
        if everyChat {
            let suffix = "-\(key)"
            let ids = Set(messages.lazy.map(\.id).filter { $0.hasPrefix("slash-notice-") && $0.hasSuffix(suffix) })
                .union(localNoteIDs(where: { $0.hasPrefix("slash-notice-") && $0.hasSuffix(suffix) }))
            for id in ids { removeLocalNote(id: id) }
            return
        }
        var chats: Set<String> = []
        if let active = activeSessionId, !active.isEmpty, sessionId.isEmpty || eventBelongsToActiveSession(sessionId) {
            chats.insert(reviewRecordSessionID(eventSessionId: active))
        }
        if let named = ChatScrollIdentityNormalization.sessionID(sessionId) {
            chats.insert(named)
            if let durable = ChatScrollIdentityNormalization.sessionID(confirmedDurableSessionID(forRuntime: sessionId)) {
                chats.insert(durable)
            }
        }
        for chat in chats { removeLocalNote(id: HermesNotice.rowID(forKey: key, chat: chat)) }
    }

    /// One row per key in each chat; a notice with no key is a row of its own.
    static func noticeRowID(_ notice: HermesNotice, chat: String) -> String {
        if let key = notice.key { return HermesNotice.rowID(forKey: key, chat: chat) }
        return "slash-notice-\(notice.id ?? UUID().uuidString)"
    }
}
