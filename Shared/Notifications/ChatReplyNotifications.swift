import Foundation

/// Reply on a finished reply's push (issue 3607): the push's category
/// carries a Reply button that takes text (and the keyboard's dictation).
/// Sending opens Conduit at the push's chat and sends the words there, as
/// typed in its composer, so nothing is sent without the user's Send.
/// Shared with the Notification Service Extension, which gives a verified
/// reply push the category; the app registers it (NotificationCategories)
/// and sends the words (ConduitApp, after the push's route opened its chat).
enum ChatReplyNotifications {
    static let categoryIdentifier = "CHAT_REPLY"
    static let replyActionIdentifier = "CHAT_REPLY_SEND"

    /// Whether a push offers Reply: a chat's reply (`response.ready`) that
    /// names its chat, outside a group room (a room's words go to every
    /// agent in it, which a one-line reply from the Lock Screen shouldn't).
    static func offersReply(type: String?, sessionID: String?, roomID: String?) -> Bool {
        guard type == "response.ready" else { return false }
        let session = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let room = roomID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !session.isEmpty && room.isEmpty
    }

    /// The words a Reply sent, trimmed; nil when there are none.
    static func replyText(_ raw: String?) -> String? {
        let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }
}
