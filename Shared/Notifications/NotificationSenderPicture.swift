import CryptoKit
import Intents
import UserNotifications

/// Puts the bot's face on a notification (Communication Notifications):
/// the notification becomes a message from the bot, an
/// `INSendMessageIntent` whose sender carries the picture Conduit left in
/// the app group (NotificationAvatars). The extension applies it to a
/// verified push, and Conduit to a call notice it posts itself
/// (HermesCallNotifications.post). One whose bot has no picture there, or
/// that iOS won't update, keeps Conduit's icon and its words unchanged.
///
/// Needs the Communication Notifications capability
/// (`com.apple.developer.usernotifications.communication`) on the app's
/// and this extension's identifiers; without it iOS ignores the update and
/// shows the push as before.
enum NotificationSenderPicture {
    static func apply(
        to content: UNMutableNotificationContent,
        sender: NotificationAvatars.Sender?,
        picture: Data?,
        completion: @escaping (UNMutableNotificationContent) -> Void
    ) {
        guard let sender, let picture else { return completion(content) }
        let image = INImage(imageData: picture)
        let person = Self.person(for: sender, picture: picture, image: image)
        let intent = INSendMessageIntent(
            recipients: recipients(of: sender, bot: person),
            outgoingMessageType: .outgoingMessageText,
            content: content.body,
            speakableGroupName: sender.groupName.map { INSpeakableString(spokenPhrase: $0) },
            conversationIdentifier: sender.conversationID,
            serviceName: nil,
            sender: person,
            attachments: nil
        )
        intent.setImage(image, forParameterNamed: \.sender)
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.donate { _ in
            // A refused donation still lets iOS draw the sender; the
            // update below is what decides.
            guard let updated = try? content.updating(from: intent),
                  let mutable = updated.mutableCopy() as? UNMutableNotificationContent
            else { return completion(content) }
            completion(mutable)
        }
    }

    /// The bot as iOS knows it. iOS may go on drawing the face it already
    /// has for a person, so one known by its profile alone kept its old
    /// picture on notifications after a change (issue 5198): a new picture
    /// makes a new person. The conversation's id doesn't move with it, so
    /// the chat's notifications stay together.
    static func person(for sender: NotificationAvatars.Sender, picture: Data, image: INImage?) -> INPerson {
        let id = personID(for: sender, picture: picture)
        return INPerson(
            personHandle: INPersonHandle(value: id, type: .unknown),
            nameComponents: nil,
            displayName: sender.displayName,
            image: image,
            contactIdentifier: nil,
            customIdentifier: id,
            isMe: false,
            suggestionType: .none
        )
    }

    /// The sender's handle with its picture's digest: the same for the same
    /// picture, in the extension and the app.
    static func personID(for sender: NotificationAvatars.Sender, picture: Data) -> String {
        let digest = SHA256.hash(data: picture).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(sender.handle)#\(digest)"
    }

    /// Who the message goes to. iOS shows the conversation's name (the
    /// push's own title: its chat, project or job) only for a group
    /// conversation, one with more than one recipient; with none it's a
    /// one-to-one message titled by the sender alone, which dropped the
    /// chat's name from every push with a bot's face, Full previews
    /// included (Eric, 2026-11-29). So a push with a title of its own goes
    /// to the user and the bot; one titled only by the bot stays one-to-one.
    static func recipients(of sender: NotificationAvatars.Sender, bot: INPerson) -> [INPerson]? {
        guard sender.groupName != nil else { return nil }
        let me = INPerson(
            personHandle: INPersonHandle(value: "conduit:me", type: .unknown),
            nameComponents: nil,
            displayName: nil,
            image: nil,
            contactIdentifier: nil,
            customIdentifier: "conduit:me",
            isMe: true,
            suggestionType: .none
        )
        return [me, bot]
    }

    /// `apply` for Conduit's own posts, which have no extension deadline to
    /// fall back on: a donation that hasn't answered within `timeout` (the
    /// app suspended before the Intents daemon replied) posts the content
    /// unchanged, so the face can never cost a notice.
    static func applied(
        to content: UNMutableNotificationContent,
        sender: NotificationAvatars.Sender?,
        picture: Data?,
        timeout: TimeInterval = 1.5
    ) async -> UNMutableNotificationContent {
        guard let sender, let picture else { return content }
        return await applied(to: content, timeout: timeout) { content, done in
            apply(to: content, sender: sender, picture: picture, completion: done)
        }
    }

    /// The race itself: `update`'s answer, or `content` unchanged once
    /// `timeout` passes, whichever comes first; the other resumes nothing.
    /// The answer cancels the timer. Apart from the donation so tests can
    /// hold it.
    static func applied(
        to content: UNMutableNotificationContent,
        timeout: TimeInterval,
        update: (UNMutableNotificationContent, @escaping (UNMutableNotificationContent) -> Void) -> Void
    ) async -> UNMutableNotificationContent {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            let fallback = DispatchWorkItem { once.resume(content) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: fallback)
            update(content) { updated in
                fallback.cancel()
                once.resume(updated)
            }
        }
    }

    /// Applies the sender's picture within `timeout`, falling back to
    /// `content` unchanged if Intents donation stalls so the Notification
    /// Service Extension still delivers the decrypted notification in time.
    static func apply(
        to content: UNMutableNotificationContent,
        sender: NotificationAvatars.Sender?,
        picture: Data?,
        timeout: TimeInterval,
        completion: @escaping (UNMutableNotificationContent) -> Void
    ) {
        guard let sender, let picture else { return completion(content) }
        apply(to: content, timeout: timeout, update: { content, done in
            apply(to: content, sender: sender, picture: picture, completion: done)
        }, completion: completion)
    }

    /// Callback-based race matching `applied(to:timeout:update:)`: invokes
    /// `completion` once with either `update`'s answer or `content` unchanged
    /// when `timeout` elapses.
    static func apply(
        to content: UNMutableNotificationContent,
        timeout: TimeInterval,
        update: (UNMutableNotificationContent, @escaping (UNMutableNotificationContent) -> Void) -> Void,
        completion: @escaping (UNMutableNotificationContent) -> Void
    ) {
        let once = CallbackOnce(completion)
        let fallback = DispatchWorkItem { once.deliver(content) }
        DispatchQueue.global().asyncAfter(deadline: .now() + max(0, timeout), execute: fallback)
        update(content) { updated in
            fallback.cancel()
            once.deliver(updated)
        }
    }

    /// Calls its completion at most once, whichever of the update or timeout
    /// finishes first.
    private final class CallbackOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var completion: ((UNMutableNotificationContent) -> Void)?

        init(_ completion: @escaping (UNMutableNotificationContent) -> Void) {
            self.completion = completion
        }

        func deliver(_ content: UNMutableNotificationContent) {
            let pending: ((UNMutableNotificationContent) -> Void)? = lock.withLock {
                defer { completion = nil }
                return completion
            }
            pending?(content)
        }
    }

    /// Resumes its continuation with the first answer only.
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UNMutableNotificationContent, Never>?

        init(_ continuation: CheckedContinuation<UNMutableNotificationContent, Never>) {
            self.continuation = continuation
        }

        func resume(_ content: UNMutableNotificationContent) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: content)
        }
    }
}
