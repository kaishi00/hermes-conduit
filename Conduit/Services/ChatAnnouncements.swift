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
        if let clarify = message.clarify, clarify.hasPendingDecision {
            return AppLocalization.string("Hermes asks: \(clarify.displayQuestion)")
        }
        if let prompt = message.inputPrompt, prompt.isAnswerable { return prompt.title }
        if let connection = message.connection, connection.isOpen { return ConnectionActivity.transcriptLine(connection) }
        return nil
    }

    /// A finished reply: whole, or only that it's there (Settings > Chat, or
    /// a reply with nothing to say, a picture alone).
    static func reply(_ text: String, from name: String, whole: Bool) -> String {
        let words = whole ? VoiceReadBack.plainSpeech(text) : ""
        guard words.isEmpty else { return "\(name): \(words)" }
        return AppLocalization.string("\(name)’s reply is ready.", table: .chat)
    }

    /// A wait goes ahead of what VoiceOver is saying; a reply waits for it.
    /// False with VoiceOver off.
    @MainActor
    @discardableResult
    static func post(_ words: String, first: Bool = false) -> Bool {
        guard UIAccessibility.isVoiceOverRunning else { return false }
        var said = AttributedString(words)
        said.accessibilitySpeechAnnouncementPriority = first ? .high : .default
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
    /// Says a card that just came into the open chat. A chat left mid-turn
    /// has the Needs you banner, and a card Hermes sends again was said.
    func announceWaiting(_ message: ChatMessage) {
        guard actingOnChatOnScreen, isSceneActive, let words = ChatAnnouncement.waiting(message),
              !announcedWaits.contains(message.waitID) else { return }
        // A Classic call asks it out loud itself. With VoiceOver off it stays
        // unsaid, for when it's on and Conduit comes back in front.
        if voiceConversationController.hasConversationSession || sayInChat(words) { announcedWaits.insert(message.waitID) }
    }

    /// Conduit is in front again: a card that came meanwhile is said now.
    func announceWaitsMissed() {
        for message in messages.suffix(20) { announceWaiting(message) }
    }

    /// Tells the chat's screen that a reply ended, once.
    func noteFinishedReply(sessionID: String, messageID: String) {
        guard actingOnChatOnScreen, let message = messages.last(where: { $0.id == messageID }), message.isAssistantReply else { return }
        // A reply to a teammate bot, which the chat folds away.
        if let asked = messages.last(where: \.startsATurn), BotTeammateMessages.inbound(asked.content) != nil { return }
        guard toldReplies.insert("\(sessionID)|\(messageID)").inserted else { return }
        finishedReplies.send(FinishedReply(sessionID: sessionID, messageID: messageID, text: message.content,
                                           failed: message.turnFailure != nil))
    }
}

private extension ChatMessage {
    /// The request a card is for: its row's own id changes as it's drawn
    /// again. An older Hermes' approval has none, and its card can be taken
    /// by the next command.
    var waitID: String {
        if let approval, approval.requestId == nil { return "\(id)|\(approval.command)|\(approval.description)" }
        return approval?.requestId ?? clarify?.requestId ?? inputPrompt?.requestId ?? connection?.opID ?? id
    }
}

/// Says each reply that ends while this chat is what's on screen.
struct FinishedReplyAnnouncer: ViewModifier {
    @EnvironmentObject private var appState: AppState
    /// The app is active and the chat's tab shows. A sheet over it is asked
    /// about as a reply ends.
    let isShown: Bool

    func body(content: Content) -> some View {
        content.onReceive(appState.finishedReplies) { reply in
            guard isShown, UIAccessibility.isVoiceOverRunning, !appState.isVoiceCallInProgress,
                  KeyboardCommands.nothingInFront else { return }
            // Read Aloud has it already.
            switch appState.messageReadAloudController.state {
            case .preparing, .playing: return
            case .idle, .failed: break
            }
            // An error's own words are the provider's; its card says what to do.
            ChatAnnouncement.post(reply.failed
                ? AppLocalization.string("The reply didn't finish.", table: .chat)
                : ChatAnnouncement.reply(reply.text, from: appState.conversationAgentIdentity.name,
                                         whole: appState.chatDisplayPreferences.readsWholeReplies))
        }
    }
}

extension View {
    /// Says a card's error as it comes: it's drawn below the button pressed.
    func announcesError(_ error: String?) -> some View {
        onChange(of: error) { _, now in
            if let now, !now.isEmpty { ChatAnnouncement.post(now, first: true) }
        }
    }
}
