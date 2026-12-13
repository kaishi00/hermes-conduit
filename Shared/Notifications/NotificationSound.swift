import Foundation
import UserNotifications

/// The sound Conduit's notifications play (an App Store review,
/// 2026-12-12: "so we can acoustically distinguish Conduit's notifications
/// from others"): iOS's own, as before and until one is picked, or one of
/// the tones Conduit ships. They are the ringtones' tones (HermesRingtone,
/// the same names), each phrase played once, so a notification from Conduit
/// sounds like its calls, only shorter; scripts/make-ringtones.py writes
/// both.
///
/// The pick is this iPhone's, in Settings > Notifications. It reaches the
/// relay with the device's preferences (`notification_sound`), which names
/// the file in each push's `sound`, and the Notification Service Extension
/// (through NotificationSharedSettings), which sets it on every push it
/// rewrites, so a sealed push plays it even from a relay that doesn't know
/// the preference. The notifications Conduit posts itself (a call's, a
/// missed call's, a card's timer, directions) play it too. A push that
/// makes no sound (its sound switched off, a passive update) stays silent:
/// the pick changes which sound plays, never whether one does.
enum NotificationSound: String, CaseIterable, Identifiable, Codable {
    /// The system's own notification sound.
    case system = "default"
    case chime
    case lantern
    case ripple
    case signal
    case beacon
    case orbit

    var id: String { rawValue }

    /// The file in the app bundle (and the extension's), by the name APNs'
    /// `sound` and UNNotificationSound take; nil for the system's own.
    var fileName: String? {
        self == .system ? nil : "notification-\(rawValue).wav"
    }

    /// The file, when the bundle running this has it.
    var bundledURL: URL? {
        guard self != .system else { return nil }
        return Bundle.main.url(forResource: "notification-\(rawValue)", withExtension: "wav")
    }

    /// What a notification plays: the system's own for `system`, or a tone
    /// whose file this bundle lacks.
    var notificationSound: UNNotificationSound {
        guard bundledURL != nil, let fileName else { return .default }
        return UNNotificationSound(named: UNNotificationSoundName(fileName))
    }

    /// The pick, as the app mirrors it for the extension.
    static var picked: NotificationSound {
        NotificationSound(rawValue: NotificationSharedSettings.notificationSoundName) ?? .system
    }

    /// The sound a notification Conduit posts itself plays.
    static var forPosted: UNNotificationSound { picked.notificationSound }

    /// A push's content with this sound, when it makes one, whichever sound
    /// its relay named; a push that makes none stays silent. The Notification
    /// Service Extension applies the pick with it.
    func applied(to content: UNNotificationContent) -> UNNotificationContent {
        guard content.sound != nil,
              let copy = (content as? UNMutableNotificationContent) ?? (content.mutableCopy() as? UNMutableNotificationContent)
        else { return content }
        copy.sound = notificationSound
        return copy
    }
}
