//
//  ChatAnnouncements.swift
//  Conduit
//
//  What VoiceOver says of the open chat by itself: once that Hermes waits on
//  the user there, and once a finished reply. The Needs you banner leaves the
//  open chat out, as its card is in it, which only someone who sees the card
//  knows. Nothing is said as a reply streams, of a chat's history, or of a
//  step's input and output.
//

import Combine
import SwiftUI
import UIKit

enum ChatAnnouncement {
    /// A card Hermes waits on, in the words it shows: never what a password
    /// card is typed with, nor an approval's command.
    static func waiting(_ message: ChatMessage) -> String? {
        if let approval = message.approval, approval.status == .pending {
            let what = ApprovalDisplayText.revealingHidden(HermesApprovalText.description(approval.description))
            return [AppLocalization.string("Hermes needs your OK."), what].filter { !$0.isEmpty }.joined(separator: " ")
        }
        if let clarify = message.clarify, clarify.needsAnswer {
            return AppLocalization.string("Hermes asks: \(clarify.displayQuestion)")
        }
        if let prompt = message.inputPrompt, prompt.status == .pending { return prompt.title }
        if let connection = message.connection, connection.needsUser { return ConnectionActivity.transcriptLine(connection) }
        return nil
    }

    /// A finished reply: whole, or only that it's there (Settings > Chat, or
    /// a reply with nothing to say, a picture alone).
    static func reply(_ text: String, from name: String, whole: Bool) -> String {
        let words = whole ? VoiceReadBack.plainSpeech(text) : ""
        guard words.isEmpty else { return "\(name): \(words)" }
        return AppLocalization.string("\(name)’s reply is ready.", table: .chat)
    }

    /// A wait goes ahead of what VoiceOver is saying; a reply waits its turn.
    /// False with VoiceOver off.
    @MainActor
    @discardableResult
    static func post(_ words: String, first: Bool = false) -> Bool {
        guard UIAccessibility.isVoiceOverRunning else { return false }
        var said = AttributedString(words)
        said.accessibilitySpeechAnnouncementPriority = first ? .high : .low
        AccessibilityNotification.Announcement(said).post()
        return true
    }
}

/// A reply that ended in the open chat, for the screen that shows it.
struct FinishedReply: Equatable {
    let sessionID: String
    let messageID: String
    let text: String
    /// The turn ended on an error, which its card explains.
    let failed: Bool
}

extension AppState {
    /// Says each card the open chat waits on that wasn't said yet, read from
    /// its rows: a card comes live, with a resume or from the saved copy, and
    /// all of them end up there. A card said once stays said.
    func announceWaits() {
        guard actingOnChatOnScreen else { return }
        let waits = messages.compactMap { message in
            ChatAnnouncement.waiting(message).map { (id: message.waitID, words: $0) }
        }
        // An approval without an id is known by its words: once none like it
        // waits, the same command asked again is another wait. Its settled
        // card stays above the new one.
        let waiting = Set(waits.map(\.id))
        for message in messages where message.approval?.requestId == nil {
            guard let approval = message.approval, !waiting.contains(message.waitID) else { continue }
            if approval.status == .approved || approval.status == .rejected || approval.status == .expired {
                announcedWaits.remove(message.waitID)
            }
        }
        for wait in waits where !announcedWaits.contains(wait.id) {
            if sayInChat(wait.words) { announcedWaits.insert(wait.id) }
        }
    }

    /// An approval without an id is known by its words. Asked just now, or
    /// gone from its card, the same words are a new wait the next time.
    func forgetSaidWait(_ approval: ChatMessage) {
        announcedWaits.remove(approval.waitID)
    }

    /// Tells the chat's screen that a reply ended, once.
    func noteFinishedReply(sessionID: String, messageID: String) {
        guard actingOnChatOnScreen, let message = messages.last(where: { $0.id == messageID }), message.isAssistantReply else { return }
        // A reply to a teammate bot, which the chat folds away.
        guard BotTeammateMessages.teammateReplies(in: messages)[messageID] == nil else { return }
        guard toldReplies.insert("\(sessionID)|\(messageID)").inserted else { return }
        finishedReplies.send(FinishedReply(sessionID: sessionID, messageID: messageID, text: message.content,
                                           failed: message.turnFailure != nil))
    }

    /// The turn ended on an error of the gateway's, with no reply of its own.
    func noteFailedReply(sessionID: String) {
        guard actingOnChatOnScreen else { return }
        finishedReplies.send(FinishedReply(sessionID: sessionID, messageID: "", text: "", failed: true))
    }
}

private extension ChatMessage {
    /// The request a card is for: its row's own id changes as it's drawn
    /// again. An older Hermes' approval has none, and the next command can
    /// take its card, so it goes by what it asks.
    var waitID: String {
        if let approval, approval.requestId == nil { return "\(approval.sessionId)|\(approval.command)|\(approval.description)" }
        return approval?.requestId ?? clarify?.requestId ?? inputPrompt?.requestId ?? connection?.opID ?? id
    }
}

/// Says what the open chat waits on and each reply that ends, while that chat
/// is what's on screen: not from under another tab, Settings beside it, a
/// sheet or a call, which speaks for itself. A wait is said once it's back.
struct OpenChatAnnouncer: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverIsOn
    /// The app is active and the chat shows.
    let isShown: Bool

    private static let looksEvery = Duration.milliseconds(700)

    /// While a connection is on its way back, a card may have been answered
    /// elsewhere meanwhile.
    private var maySayWaits: Bool {
        voiceOverIsOn && isShown && !appState.isVoiceCallInProgress && !appState.chatIsRecoveringConnection
    }

    func body(content: Content) -> some View {
        content
            .task(id: maySayWaits) {
                guard maySayWaits else { return }
                // Only with VoiceOver on. A look, not an event: a card can
                // come under a sheet, which tells nobody as it closes.
                var seen: (chat: String?, revision: UInt64)?
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.looksEvery)
                    guard !Task.isCancelled else { return }
                    let now = (chat: appState.activeSessionId, revision: appState.chatTranscriptRevision)
                    if let seen, seen == now { continue }
                    guard KeyboardCommands.nothingInFront else { continue }
                    seen = now
                    appState.announceWaits()
                }
            }
            .onReceive(appState.finishedReplies) { reply in
                guard isShown, voiceOverIsOn, !appState.isVoiceCallInProgress, KeyboardCommands.nothingInFront else { return }
                // An error's own words are the provider's; its card says what to do.
                if reply.failed {
                    ChatAnnouncement.post(AppLocalization.string("The reply didn't finish.", table: .chat))
                    return
                }
                // Read replies aloud reads it, or an earlier one is being read.
                guard !(ReadRepliesAloud.isOn(appState.appDefaults) && appState.readAloudUnavailableReason == nil) else { return }
                switch appState.messageReadAloudController.state {
                case .preparing, .playing: return
                case .idle, .failed: break
                }
                ChatAnnouncement.post(ChatAnnouncement.reply(
                    reply.text, from: appState.conversationAgentIdentity.name,
                    whole: appState.chatDisplayPreferences.readsWholeReplies))
            }
    }
}

private struct ErrorAnnouncer: ViewModifier {
    @EnvironmentObject private var appState: AppState
    let error: String?
    let key: String
    let alreadyThere: Bool
    @Environment(\.v2Shell) private var shell
    @Environment(\.isInSheetOverChat) private var isInSheet

    /// The key too: the next press can be refused in the same words before
    /// the view is drawn without them. The refusal that went is forgotten
    /// where it's cleared (`BotWorkStore.onRefusalGone`).
    private struct Shown: Equatable {
        let error: String?
        let key: String
    }

    func body(content: Content) -> some View {
        content.onChange(of: Shown(error: error, key: key), initial: true) { before, now in
            guard let words = now.error, !words.isEmpty else { return appState.forgetSaidError(now.key) }
            // As the view comes, both are the same.
            guard before != now || alreadyThere,
                  shell.chatTakesKeys, isInSheet || KeyboardCommands.nothingInFront else { return }
            appState.sayError(words, key: now.key)
        }
    }
}

/// Says the errors of a card answered in the deck under a Duo's crease. Being
/// sent, the card leaves the deck, and what drew it can't see how that ended:
/// it comes back with its error, or stays in the transcript, expired and out
/// of sight. This watches it all along, another card come after it or not.
struct DeckCardErrors: View {
    @EnvironmentObject private var appState: AppState
    let cardInDeck: String?
    /// The deck's last cards, the newest last, and any older one whose
    /// answer is still on its way.
    @State private var watched: [String] = []

    var body: some View {
        let cards = watched.compactMap { id in appState.messages.last { $0.id == id } }
        ZStack {
            ForEach(cards.flatMap(\.cardErrors)) { error in
                Color.clear.announcesError(error.words, key: error.id)
            }
        }
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
        .onChange(of: cardInDeck, initial: true) { _, id in
            guard let id else { return }
            let there = watched.filter { was in was != id && appState.messages.contains { $0.id == was } }
            let recent = Set(there.suffix(3))
            watched = there.filter { was in
                recent.contains(was) || appState.messages.last { $0.id == was }?.isCardAnswerOnItsWay == true
            } + [id]
        }
    }
}

extension ChatMessage {
    struct CardError: Identifiable, Equatable {
        /// `announcesError`'s key, as the card itself has it.
        let id: String
        let words: String?
    }

    /// An answer given on this card is still being sent, so it can yet fail.
    var isCardAnswerOnItsWay: Bool {
        approval?.status == .submitting || inputPrompt?.status == .submitting
            || clarify?.questions.contains { $0.status == .submitting } == true
    }

    static func questionErrorKey(card: String, question: String) -> String { "\(card)|\(question)" }

    /// Each error this card can show, with none yet too.
    var cardErrors: [CardError] {
        if let approval { return [CardError(id: id, words: approval.error.map(ApprovalDisplayText.revealingHidden))] }
        if let inputPrompt { return [CardError(id: id, words: inputPrompt.error)] }
        guard let clarify else { return [] }
        return [CardError(id: id, words: clarify.error)] + clarify.questions.map {
            CardError(id: Self.questionErrorKey(card: id, question: $0.id), words: $0.error)
        }
    }
}

extension AppState {
    /// Says an error once for all the views that draw it: a card moves
    /// between the transcript and a Duo's deck, and a workstream's refusal is
    /// on the Work panel and on its chat's bar.
    func sayError(_ words: String, key: String) {
        guard saidErrors[key] != words, sayInChat(words) else { return }
        saidErrors[key] = words
    }

    /// The error is gone: the same one is news when it comes back.
    func forgetSaidError(_ key: String) {
        saidErrors[key] = nil
    }
}

extension View {
    /// Says a card's error as it comes: it's drawn below the button pressed.
    /// Not from under another tab, Settings or a sheet; a sheet that has such
    /// cards of its own sets `isInSheetOverChat`.
    /// `key`: what the error is of, the same in every view that draws it, so
    /// it's said once.
    /// `alreadyThere`: one that came while the view was away too. Not for a
    /// chat's rows, whose old errors would be said as they scroll in.
    func announcesError(_ error: String?, key: String, alreadyThere: Bool = false) -> some View {
        modifier(ErrorAnnouncer(error: error, key: key, alreadyThere: alreadyThere))
    }
}

extension EnvironmentValues {
    /// These cards are in a sheet (a call's, a bot's overview), not in the
    /// chat under it, which has the same ones.
    @Entry var isInSheetOverChat = false
}
