//
//  ChatLatestPreviews.swift
//  Conduit
//
//  Each chat's newest message the chat shows, for the Chats list's second
//  line (issue 3717). Hermes' listing carries only its first prompt
//  (`preview`), which the title already says; the notifier plugin's
//  `/sessions/latest-preview` (0.221+) reads the newest one.
//

import Foundation

struct ChatLatestPreviews: Equatable {
    /// One chat's newest shown message, as the host answered for the row
    /// listed then.
    struct Entry: Equatable {
        /// The row's message count and last activity when it was asked about.
        var count: Int?
        var activity: TimeInterval?
        /// The user's own message (the list writes "You: …").
        var fromUser: Bool
        /// As the plugin sends it (whitespace folded, at most 300
        /// characters, notifier#1240); empty when the host had no shown
        /// message for the chat, or couldn't tell.
        var text: String

        /// Whether this answer still holds for the row as it's listed now.
        func answers(_ session: SessionSummary) -> Bool {
            count == session.messageCount && activity == session.lastActivityAt
        }
    }

    /// What one ask sent for a chat, by the id it asked with.
    struct Ask: Equatable {
        var count: Int?
        var activity: TimeInterval?
    }

    /// Profile, then the stored chat id the host was asked with.
    private(set) var entries: [String: [String: Entry]] = [:]

    /// The most chats one ask names (the plugin's cap).
    static let batch = 200
    /// The most chats kept per profile; past it, only the chats just asked
    /// about stay.
    static let maxPerProfile = 2000

    /// Hermes stores a chat's rows under its stored id; a compressed chat's
    /// new rows land in its newest segment, which the row names.
    static func key(for session: SessionSummary) -> String {
        session.storedSessionId ?? session.id
    }

    func entry(for session: SessionSummary, profile: String) -> Entry? {
        entries[profile]?[Self.key(for: session)]
    }

    /// The row's newest message to show, or nil to keep Hermes' preview: no
    /// answer yet, or none to give. A chat that moved since keeps its last
    /// answer until the next one lands.
    func shown(for session: SessionSummary, profile: String) -> Entry? {
        guard let entry = entry(for: session, profile: profile), !entry.text.isEmpty else { return nil }
        return entry
    }

    /// The rows to ask about: never asked, or moved since (a new message,
    /// or new activity), newest first as listed.
    func needing(_ sessions: [SessionSummary], profile: String) -> [SessionSummary] {
        sessions.filter { session in
            guard session.messageCount != nil || session.lastActivityAt != nil else { return false }
            return entry(for: session, profile: profile)?.answers(session) != true
        }
    }

    /// Folds in the host's answer for `asked`. A chat the host left out (it
    /// couldn't tell) keeps the text it had, so it isn't asked about again
    /// until it moves.
    mutating func record(_ values: [String: Entry], asked: [String: Ask], profile: String) {
        var current = entries[profile] ?? [:]
        for (id, ask) in asked {
            if let value = values[id] {
                current[id] = value
            } else {
                var kept = current[id] ?? Entry(count: nil, activity: nil, fromUser: false, text: "")
                kept.count = ask.count
                kept.activity = ask.activity
                current[id] = kept
            }
        }
        if current.count > Self.maxPerProfile {
            current = current.filter { asked[$0.key] != nil }
        }
        if entries[profile] != current { entries[profile] = current }
    }

    /// Parses the plugin's `latest-preview` reply for the chats in `asked`,
    /// or nil when it isn't a successful read.
    static func values(from response: [String: Any], asked: [String: Ask]) -> [String: Entry]? {
        guard response["ok"] as? Bool == true, let sessions = response["sessions"] as? [String: Any] else { return nil }
        var values: [String: Entry] = [:]
        for (id, value) in sessions {
            guard let ask = asked[id] else { continue }
            if value is NSNull {
                values[id] = Entry(count: ask.count, activity: ask.activity, fromUser: false, text: "")
            } else if let object = value as? [String: Any], let text = object["text"] as? String {
                values[id] = Entry(
                    count: ask.count,
                    activity: ask.activity,
                    fromUser: object["role"] as? String == "user",
                    text: text.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }
        return values
    }
}
