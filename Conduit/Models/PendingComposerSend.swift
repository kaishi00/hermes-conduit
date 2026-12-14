//
//  PendingComposerSend.swift
//  Conduit
//
//  A message sent while its chat was still on its way: the saved copy at
//  launch, a New Chat Hermes hasn't created yet, or a chat reconnecting
//  (AppState+PendingSend.swift).
//

import Foundation

/// It shows as "Sends when connected" and goes through the normal send once
/// its chat is ready. It is tied to that chat: if another one opens instead,
/// or the app stops first, it goes back into its chat's draft and is never
/// sent on its own.
struct PendingComposerSend: Codable, Equatable, Identifiable {
    let id: UUID
    /// The words as typed: what the bubble shows and what goes back into
    /// the composer if it isn't sent.
    var draftText: String
    /// The quotes attached (#385, desktop issue 1672), kept so they can go
    /// back into the composer as their chips. `replyAuthor` and
    /// `replyText` are the first quote's, all a send saved before several
    /// quotes held.
    var replyAuthor: String?
    var replyText: String?
    var replyQuotes: [ComposerQuote]?
    let dashboardID: UUID
    let profile: String
    /// Every id its chat is known by. Empty for a New Chat.
    var sessionIDs: Set<String>
    /// The id its chat's draft is kept under.
    var draftSessionID: String
    /// Sent in a New Chat Hermes hadn't created yet.
    let isNewChat: Bool
    /// Its chat's title, for the notice when it isn't sent.
    let title: String
    let queuedAt: Date

    /// Every id its chat answers to, the draft's among them.
    var chatSessionIDs: Set<String> {
        isNewChat ? [] : sessionIDs.union([draftSessionID])
    }

    var draftKey: ComposerDraftKey {
        ComposerDraftKey(dashboard: dashboardID, profile: profile, sessionID: draftSessionID)
    }

    var replyReference: ComposerReplyReference? {
        if let replyQuotes, let reference = ComposerReplyReference(quotes: replyQuotes) { return reference }
        guard let replyAuthor, let replyText else { return nil }
        return ComposerReplyReference(authorName: replyAuthor, text: replyText)
    }

    private mutating func keep(_ reference: ComposerReplyReference?) {
        replyAuthor = reference?.authorName
        replyText = reference?.text
        replyQuotes = reference?.quotes
    }

    /// What goes to Hermes: the words, with the quoted reply when there is one.
    var outboundText: String {
        ComposerReplyReference.outboundText(draftText, hasAttachments: false, replyingTo: replyReference)
    }

    /// The draft it goes back into the composer as.
    var draft: ComposerDraft {
        ComposerDraft(text: draftText, attachments: [], replyReference: replyReference)
    }

    init(
        id: UUID = UUID(),
        draftText: String,
        replyReference: ComposerReplyReference?,
        dashboardID: UUID,
        profile: String,
        sessionIDs: Set<String>,
        draftSessionID: String,
        isNewChat: Bool,
        title: String,
        queuedAt: Date = Date()
    ) {
        self.id = id
        self.draftText = draftText
        self.replyAuthor = replyReference?.authorName
        self.replyText = replyReference?.text
        self.replyQuotes = replyReference?.quotes
        self.dashboardID = dashboardID
        self.profile = profile
        self.sessionIDs = sessionIDs
        self.draftSessionID = draftSessionID
        self.isNewChat = isNewChat
        self.title = title
        self.queuedAt = queuedAt
    }

    /// Another send before this one went: one message, in the order typed,
    /// its quotes after the ones already attached.
    func appending(_ more: String, replyReference moreReply: ComposerReplyReference?) -> PendingComposerSend {
        var combined = self
        combined.draftText = ComposerDraft.joined(draftText, more)
        if let moreReply {
            combined.keep(replyReference.map { $0.adding(moreReply) } ?? moreReply)
        }
        return combined
    }
}

extension ComposerDraft {
    /// Two drafts' words as one, the first above the second.
    static func joined(_ first: String, _ second: String) -> String {
        let top = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let bottom = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if top.isEmpty { return second }
        if bottom.isEmpty { return first }
        return first + "\n\n" + second
    }

    /// `restored` put back over this draft: its words first, then what was
    /// typed since; the quotes already there stay, and the restored ones
    /// come back as chips after them rather than being lost.
    func restoring(_ restored: ComposerDraft) -> ComposerDraft {
        let quotes: ComposerReplyReference?
        if let kept = replyReference, let other = restored.replyReference {
            quotes = kept.adding(other)
        } else {
            quotes = replyReference ?? restored.replyReference
        }
        return ComposerDraft(
            text: Self.joined(restored.text, text),
            attachments: attachments + restored.attachments,
            replyReference: quotes
        )
    }
}
