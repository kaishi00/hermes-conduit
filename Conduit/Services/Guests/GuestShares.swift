import Foundation

/// What another app shared to a bot (the share sheet), in a new chat with it: the files are on
/// the chat's draft and the words in its box, apart from any other new chat's. Nothing goes until
/// the guest taps Send, and closing it unsent throws it away.
@MainActor
final class GuestSharedChat: Identifiable {
    nonisolated let id: UUID
    let model: GuestChatModel
    /// Takes the share out of the inbox: it was sent, thrown away, or its bot is gone.
    let settle: @MainActor () -> Void

    init(id: UUID, model: GuestChatModel, settle: @escaping @MainActor () -> Void) {
        self.id = id
        self.model = model
        self.settle = settle
    }

    var owner: String { model.session.access.ownerInbox }
}

/// Something shared that couldn't open, and why.
struct GuestShareNotice: Identifiable, Equatable {
    let id = UUID()
    let message: String

    var title: String { AppLocalization.string("What you shared wasn't opened", table: .rooms) }
}

extension GuestApp {
    enum SharedDraftOutcome {
        case opened
        /// Its bot isn't shared with this device any more, or was taken back and shared again
        /// since: dropped, and said so.
        case gone
        /// The guest record can't be read now: the draft stays where it is.
        case waiting
    }

    /// Opens a draft the share sheet left for one of these bots. Only the sharing it was made for
    /// gets it: not a later one of the same bot, and no other bot in its place. It stays in the
    /// inbox until `settle`, so a quit before Send loses nothing.
    func openShared(_ draft: ShareDraftPending, from inbox: ShareDraftInbox,
                    settle: @escaping @MainActor () -> Void = {}) async -> SharedDraftOutcome {
        guard let guest = draft.envelope.guest else { return .waiting }
        if store.unreadable { store.reload() }
        guard !store.unreadable else { return .waiting }
        refresh()
        guard let session = self.session(ownerInbox: guest.owner), session.isLive,
              let bot = session.access.bots.first(where: { $0.id == guest.bot }), session.share(of: bot.id) == guest.share else {
            sayShareGone()
            return .gone
        }
        let id = draft.envelope.id
        let model = GuestChatModel(session: session, bot: bot, chat: nil, downloads: downloads(for: guest.owner),
                                   draft: "share:" + id.uuidString, uploadsRoot: uploadsRoot)
        let words = await model.takeShared(
            files: draft.envelope.attachments.map { (url: inbox.file(for: $0, in: draft), name: $0.displayName) },
            text: draft.envelope.text)
        // Left, revoked or taken back while the files were copied.
        guard self.session(ownerInbox: guest.owner) === session, session.isLive, !model.sharingEnded else {
            model.discardDraft()
            sayShareGone()
            return .gone
        }
        model.boxWords = words
        // Out of the inbox before the message goes, so a quit in between never offers it again.
        model.onSend = settle
        let chat = GuestSharedChat(id: id, model: model, settle: settle)
        sharedChat = chat
        // The saved list may be behind the owner's: asked while the guest reads the draft.
        Task { [weak self] in
            await session.refreshBots()
            guard let self, self.sharedChat === chat, model.sharingEnded else { return }
            self.closeShared()
        }
        return .opened
    }

    /// The shared chat was closed. Sent, it's a chat like any other; one never sent goes, and says
    /// so when its bot's sharing is why. One closed while its message was going comes back if it
    /// didn't go (a refusal, a file not taken), so its words and files are never lost unseen.
    func closeShared() {
        guard let chat = sharedChat else { return }
        sharedChat = nil
        let model = chat.model
        if model.sending, !model.sharingEnded {
            sharesUnderWay.insert(chat.id)
            Task { [weak self] in
                while model.sending { try? await Task.sleep(nanoseconds: 100_000_000) }
                guard let self else { return }
                if self.sessions[chat.owner] === model.session, model.session.isLive, model.neverSent || model.hasUnsentDraft {
                    self.sharedChat = chat
                    if model.sharingEnded { self.closeShared() }
                }
                self.sharesUnderWay.remove(chat.id)
            }
            return
        }
        guard model.chat == nil else { return }
        if model.neverSent, model.sharingEnded { sayShareGone() }
        model.discardDraft()
        chat.settle()
    }

    func sayShareGone() { sayShare(GuestChatModel.refusal("stale_bot", bot: "") ?? "") }

    /// Adds to a notice not yet read rather than taking its place.
    func sayShare(_ message: String) {
        guard let up = shareNotice?.message else {
            shareNotice = GuestShareNotice(message: message)
            return
        }
        if !up.contains(message) { shareNotice = GuestShareNotice(message: up + "\n\n" + message) }
    }
}
