import Foundation

/// Bot pictures on notifications: each push shows the face of the bot it
/// is from, not Conduit's icon (iOS Communication Notifications).
///
/// The app keeps its profile photos in its own Documents
/// (ProfileAppearanceStore), which the Notification Service Extension
/// can't read. Every write there leaves a small still copy here, in the app
/// group, so the extension finds the bot's face offline, at once, and
/// without Conduit running: a moving picture's first frame, at most
/// `maxPixels` on a side, as PNG. Copies are scoped to the saved dashboard
/// as the photos are (#148: every Hermes has a "default"), and keyed by the
/// profile id trimmed and lowercased, as routing reads it.
enum NotificationAvatars {
    static let directoryName = "notification-avatars"
    /// Notifications draw the face at most about 60 pt; 3x plus headroom.
    static let maxPixels = 256
    static let unscopedBucket = "unscoped"
    /// The app group the copies live in: the Notification Service
    /// Extension's, and the widgets' (the Bots widget draws each bot's face,
    /// issue 3666). The same group as NotificationE2E's, named here so a
    /// target that only reads the pictures needs only this file.
    static let appGroup = "group.com.milim.relay.notifications"

    /// The app group folder; nil where the target has no app group (the
    /// Watch, a unit test host without the entitlement).
    static var sharedRoot: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    /// The profile id as routing reads it, nil when empty.
    static func profileKey(_ profile: String?) -> String? {
        let key = profile?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return key.isEmpty ? nil : key
    }

    /// A dashboard id in any case spelling, as the photos' folder names it.
    static func bucket(_ dashboardID: String?) -> String {
        dashboardID.flatMap(UUID.init(uuidString:))?.uuidString ?? unscopedBucket
    }

    static func fileName(for profileKey: String) -> String {
        let encoded = Data(profileKey.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return "profile-\(encoded).png"
    }

    static func url(profile: String?, dashboardID: String?, root: URL?) -> URL? {
        guard let root, let key = profileKey(profile) else { return nil }
        return root
            .appendingPathComponent(bucket(dashboardID), isDirectory: true)
            .appendingPathComponent(fileName(for: key), isDirectory: false)
    }

    /// The copy's bytes for the extension; nil when the bot has no picture
    /// here yet, which keeps Conduit's icon on that push.
    static func picture(profile: String?, dashboardID: String?, root: URL? = sharedRoot) -> Data? {
        guard let url = url(profile: profile, dashboardID: dashboardID, root: root) else { return nil }
        return try? Data(contentsOf: url)
    }
}
