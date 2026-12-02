import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writing and removing the copies, and a push's sender, for the app and
/// the Notification Service Extension (reading them: NotificationAvatarFiles.swift).
extension NotificationAvatars {
    /// Writes the still copy of `source` (PNG, JPEG, WebP or APNG).
    /// Returns false when the bytes aren't an image or the folder can't be
    /// written; the push then shows Conduit's icon, as before.
    @discardableResult
    static func store(_ source: Data, profile: String?, dashboardID: String?, root: URL? = sharedRoot) -> Bool {
        guard let url = url(profile: profile, dashboardID: dashboardID, root: root),
              let still = stillPNG(source) else { return false }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            if (try? Data(contentsOf: url)) != still {
                try still.write(to: url, options: .atomic)
            } else {
                // Same still (a photo saved again, re-encoded): the copy is
                // current, so its date moves too, or `needsCopy` would call
                // it stale and the launch pass reread the photo every launch.
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            }
            return true
        } catch {
            return false
        }
    }

    static func remove(profile: String?, dashboardID: String?, root: URL? = sharedRoot) {
        guard let url = url(profile: profile, dashboardID: dashboardID, root: root) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Remove Dashboard: its pictures go with its photos.
    static func removeAll(dashboardID: String?, root: URL? = sharedRoot) {
        guard let root else { return }
        try? FileManager.default.removeItem(
            at: root.appendingPathComponent(bucket(dashboardID), isDirectory: true)
        )
    }

    /// Whether the copy is missing or older than the photo it came from, for
    /// the launch pass that fills in photos saved before this existed.
    /// A just-written copy may carry the writer's clock rather than the
    /// photo's, so the staleness test is one-sided: it never calls a fresh
    /// copy stale, only a missing or genuinely older one.
    static func needsCopy(of source: URL, profile: String?, dashboardID: String?, root: URL? = sharedRoot) -> Bool {
        guard let copy = url(profile: profile, dashboardID: dashboardID, root: root) else { return false }
        func modified(_ url: URL) -> Date? {
            try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        guard let copied = modified(copy) else { return true }
        return (modified(source) ?? .distantFuture) > copied
    }

    /// The first frame, scaled down to `maxPixels` on its longer side
    /// (never up), as PNG so a transparent picture stays transparent.
    static func stillPNG(_ data: Data, maxPixels: Int = maxPixels) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    // MARK: The sender iOS shows

    /// Who a push is from, as iOS's communication notification shows it:
    /// the bot, with its face, in a conversation per chat. `groupName` is
    /// the notification's own title ("Response ready", a chat's title),
    /// so the push keeps the title it had above the bot's name (the
    /// subtitle Conduit already wrote), instead of iOS replacing it with
    /// the sender's name; nil when the title is only the bot's name.
    struct Sender: Equatable {
        let handle: String
        let displayName: String
        let conversationID: String
        let groupName: String?
    }

    /// nil when the push names no profile: it has no bot to show. The
    /// conversation is the chat's (a room thread, else a session id),
    /// scoped to the dashboard and shared by every bot in the chat, so two
    /// bots' pushes for one room join one conversation (Apple requires
    /// messages of a conversation to share an identifier); the `chat/`
    /// segment keeps a chat id from ever colliding with a profile id, which
    /// the chatless fallback (`handle`) keys by. The sender's `handle`,
    /// which carries its face, is the fallback when the push names no chat.
    static func sender(
        profile: String?, dashboardID: String?, botName: String, title: String, conversation: String?
    ) -> Sender? {
        guard let key = profileKey(profile) else { return nil }
        let handle = "conduit:\(bucket(dashboardID))/\(key)"
        let chat = conversation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // On one line, as the bot's name is spelled, so a title that is only
        // the bot's name (a Bot Chat's, a reply's outside a named chat) matches it.
        let heading = NotificationCopy.oneLine(title)
        return Sender(
            handle: handle,
            displayName: botName,
            conversationID: chat.isEmpty ? handle : "conduit:\(bucket(dashboardID))/chat/\(chat)",
            groupName: heading.isEmpty || heading == botName ? nil : heading
        )
    }
}
