import Foundation

/// Bots' picture revisions (desktop issue 2086). Hermes' roster says only
/// whether a bot has a picture, and nothing is broadcast when the file
/// changes, so a picture a host-side script swapped (one that follows what
/// the bot is doing, say) showed only after a pull on the Bots list or the
/// profile picker's 10 minutes. The plugin gives each bot's picture file a
/// revision (`/profiles/avatars`, its `bot-picture-revisions`), asked on each
/// roster read and on a round while the Bots tab shows; a picture is read
/// again only when its revision moves.
enum BotPictureRevisions {
    static let capability = "bot-picture-revisions"
    static let path = "/api/plugins/conduit_push/profiles/avatars"
    /// The round while the Bots tab shows.
    static let round: Duration = .seconds(15)

    static func route(names: [String]) -> String? {
        guard !names.isEmpty, let joined = DashboardPath.encodedQueryComponent(names.joined(separator: ",")) else { return nil }
        return "\(path)?names=\(joined)"
    }

    struct Moves: Equatable {
        /// Every revision seen, the answer's taken over the earlier ones;
        /// "" for a bot without a picture.
        var revisions: [String: String]
        /// The bots whose picture is read again.
        var moved: [String]
    }

    /// What an answer moved. A bot seen for the first time moves nothing:
    /// the picture read this run is the one it names, or is read from it.
    static func moves(seen: [String: String], answer: [String: Any]) -> Moves {
        var result = Moves(revisions: seen, moved: [])
        guard let revisions = answer["revisions"] as? [String: Any] else { return result }
        for name in revisions.keys.sorted() {
            let revision = revisions[name] as? String ?? ""
            let earlier = seen[name]
            result.revisions[name] = revision
            guard let earlier, earlier != revision else { continue }
            result.moved.append(name)
        }
        return result
    }

    /// Whether the roster says a bot has a picture where its revision says
    /// it hasn't, or the other way: a picture added or taken away on the
    /// host, or before the roster was read. The roster is read again.
    static func rosterDisagrees(hasAvatar: [String: Bool], revisions: [String: String]) -> Bool {
        hasAvatar.contains { name, has in revisions[name].map { $0.isEmpty == has } ?? false }
    }
}
