import Combine
import Foundation

/// How asking a shared bot from Siri or a shortcut ended.
enum GuestAskOutcome: Equatable {
    case answered(String)
    /// It answered with a picture, a file or a card, which only the chat shows.
    case answeredInChat
    case sent
    case stillWorking
    /// The bot asked a question or wants an approval, which the chat takes.
    case needsInput
    /// The owner hasn't confirmed it: it may have gone, and the session keeps asking after it.
    case unconfirmed

    func text(bot: String) -> String {
        switch self {
        case .answered(let reply): return reply
        case .answeredInChat: return String(format: AppLocalization.string("%@ answered. Open the chat in Conduit to see it.", table: .rooms), bot)
        case .sent: return String(format: AppLocalization.string("Sent to %@.", table: .rooms), bot)
        case .stillWorking:
            return String(format: AppLocalization.string("%@ is still working on it. The answer will be in the chat in Conduit.", table: .rooms), bot)
        case .needsInput: return String(format: AppLocalization.string("%@ needs your answer. Open the chat in Conduit.", table: .rooms), bot)
        case .unconfirmed:
            return String(format: AppLocalization.string("%@ hasn't confirmed your message yet. Check the chat in Conduit before you send it again.", table: .rooms), bot)
        }
    }
}

extension GuestApp {
    /// One send as it stands, kept apart from the run that waits on it.
    private final class Asked {
        var turn: String?
        var refusal: String?
        var reply: GuestTranscript?
    }

    /// Sends words to a shared bot in a new chat, as typing them does, and waits for the reply
    /// until `deadline` when asked to. Always a new chat, so nothing lands in one others read by
    /// surprise. A bot no longer shared gets nothing, nor does one shared again since it was
    /// picked; no other bot does in its place.
    func ask(_ guest: ShareDraftGuest, text: String, waitsForAnswer: Bool, deadline: Date,
             now: () -> Date = Date.init) async throws -> (outcome: GuestAskOutcome, bot: String) {
        if store.unreadable { store.reload() }
        guard !store.unreadable else { throw ShortcutSendError.notConnected }
        refresh()
        guard let session = self.session(ownerInbox: guest.owner), session.isLive,
              let bot = session.access.bots.first(where: { $0.id == guest.bot }), session.share(of: bot.id) == guest.share else {
            throw ShortcutSendError(message: GuestChatModel.refusal("stale_bot", bot: guest.bot) ?? "")
        }
        let stillShared: @MainActor () -> Bool = {
            session.isLive && session.access.bots.contains { $0.id == bot.id } && session.share(of: bot.id) == guest.share
        }
        let asked = Asked()
        // Followed as it changes: an open chat can retire a finished reply before the next look.
        let watching = session.$transcripts.sink { turns in
            if let turn = asked.turn, let reply = turns[turn] { asked.reply = reply }
        }
        defer { watching.cancel() }
        // Its own task: a run iOS or the user stops never stops a send halfway, which would lose
        // track of a message the owner may already have.
        Task { @MainActor in
            guard stillShared() else {
                asked.refusal = "stale_bot"
                return
            }
            do {
                _ = try await session.send(chat: "new", bot: bot.id, text: text, onTurn: { asked.turn = $0 })
            } catch let error as GuestRequestError {
                asked.refusal = error.code
            } catch is CancellationError {
                asked.refusal = "revoked"
            } catch {
                asked.refusal = "unavailable"
            }
        }
        while true {
            if let code = asked.refusal {
                throw ShortcutSendError(message: GuestChatModel.refusal(code, bot: bot.name) ?? String(
                    format: AppLocalization.string("Couldn't reach %@'s Hermes. Check your connection and try again.", table: .rooms),
                    session.access.ownerName))
            }
            // Taken back while it ran: its answer, here already or not, isn't this guest's to read any more.
            guard stillShared() else {
                throw ShortcutSendError(message: GuestChatModel.refusal("revoked", bot: bot.name) ?? "")
            }
            if let reply = asked.reply {
                switch reply.state {
                case .done:
                    guard waitsForAnswer else { return (.sent, bot.name) }
                    let words = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (words.isEmpty ? .answeredInChat : .answered(words), bot.name)
                case .failed(let code, let tools):
                    // Refused before it ran, or it stopped partway.
                    let ran = !(tools ?? []).isEmpty || !reply.text.isEmpty
                    throw ShortcutSendError(message: (ran ? nil : GuestChatModel.refusal(code, bot: bot.name)) ?? GuestChatModel.didntFinish)
                case .lost:
                    throw ShortcutSendError(message: GuestChatModel.didntFinish)
                case .arriving, .checking:
                    if waitsForAnswer, reply.openPrompt != nil { return (.needsInput, bot.name) }
                }
            }
            let accepted = asked.turn.map { session.acceptedTurns.contains($0) } ?? false
            if accepted, !waitsForAnswer { return (.sent, bot.name) }
            guard now() < deadline else { return (accepted ? .stillWorking : .unconfirmed, bot.name) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
