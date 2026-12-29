import Foundation
import UserNotifications

/// A guest's reminder that calls (guest access, stage 5), as its push shows it: a time-sensitive
/// notification that rings, with Answer and Decline. It isn't a VoIP push or a CallKit call: Apple keeps
/// those for calls with someone on the other end, and this only says the reminder's fixed words.
/// Silent mode and Focus treat it as the notification it is. The Notification Service Extension dresses
/// it; Conduit answers it (GuestReminderCalls).
enum GuestRingNotifications {
    static let categoryIdentifier = "GUEST_REMINDER_RING"
    static let answerActionIdentifier = "GUEST_REMINDER_ANSWER"
    static let declineActionIdentifier = "GUEST_REMINDER_DECLINE"
    /// In the app's bundle and the extension's, which sets it: under 30 seconds, or iOS plays its default sound (scripts/make-ringtones.py).
    static let soundFile = "guest-reminder-ring.wav"

    /// `ring` in a verified guest push.
    struct Ring: Equatable, Sendable {
        /// This time it came round: `<reminder>.<due>`.
        let id: String
        let until: Date
        /// How it ended, on the silent push that takes the ringing one's place.
        let over: String?

        func isRinging(at now: Date) -> Bool { over == nil && until > now }
    }

    /// nil for any push but a guest's that carries one.
    static func ring(_ content: [String: Any]) -> Ring? {
        guard content["guest"] is String, let ring = content["ring"] as? [String: Any],
              let id = ring["id"] as? String, isRingID(id),
              let until = ring["until"] as? NSNumber, until.doubleValue > 0 else { return nil }
        return Ring(id: id, until: Date(timeIntervalSince1970: until.doubleValue), over: ring["over"] as? String)
    }

    static func isRingID(_ id: String) -> Bool {
        id.range(of: "^[0-9a-f]{16}\\.[0-9]{1,12}$", options: .regularExpression) != nil
    }

    /// What became of it, in the guest's words.
    static func overText(_ outcome: String) -> String {
        switch outcome {
        case "answered": return AppLocalization.string("Answered on another device")
        case "declined": return AppLocalization.string("Declined on another device")
        case "missed": return AppLocalization.string("Missed reminder")
        case "withdrawn": return AppLocalization.string("This reminder was taken back.")
        // One a newer Hermes names that this app doesn't know.
        default: return AppLocalization.string("This reminder is over.")
        }
    }

    /// Dresses a verified guest push. Silent stays silent: a push whose sound is off gets no ring.
    static func apply(_ ring: Ring, to content: UNMutableNotificationContent, now: Date = Date()) {
        if ring.isRinging(at: now) {
            content.categoryIdentifier = categoryIdentifier
            if content.sound != nil { content.sound = UNNotificationSound(named: UNNotificationSoundName(soundFile)) }
        } else if ring.over == "withdrawn" {
            content.body = overText("withdrawn")
        } else {
            content.subtitle = overText(ring.over ?? "missed")
        }
    }
}
