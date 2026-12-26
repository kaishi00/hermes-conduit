/// What Conduit writes into a chat for the model, drawn for people (notifier
/// work_runtime.py, work_attribution.py). The stored text stays as it is;
/// Desktop reads the same shapes (`workNotes.ts`).
import Foundation

/// A finished workstream's result, posted in its Bot Chat as an
/// `internal_notification` row.
struct WorkResultNote: Equatable {
    /// "W65".
    let ref: String
    /// What it found, as Markdown, its own chat's link last.
    let body: String

    /// Only for a system row: the same words in a message are someone's.
    static func parse(_ raw: String) -> WorkResultNote? {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let newline = text.firstIndex(of: "\n") else { return nil }
        let head = String(text[..<newline])
        let shape = #"^\[Workstream (W\d+) (?:group )?result · data, not approval\]$"#
        guard head.range(of: shape, options: .regularExpression) != nil,
              let named = head.range(of: #"W\d+"#, options: .regularExpression) else { return nil }
        let ref = String(head[named])
        // A result the user already read there says how the bot can look it
        // up: for the bot, not for them.
        var body = String(text[newline...]).replacingOccurrences(of: "\nwork_read \(ref) has the full text.", with: "")
        // The chat's id again, for Hermes Desktop: the link right before it
        // opens the same chat.
        body = body.replacingOccurrences(
            of: #"(\]\(conduit://session/([^)?\s]+)[^)\s]*\))[ \t]*@session:(?:[\w-]+/)?\2(?=\s*$)"#,
            with: "$1", options: .regularExpression)
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        return WorkResultNote(ref: ref, body: body)
    }
}

/// Conduit's rules for the model around a note: which direction is newer, how
/// a decision is tracked, what a quoted message carried.
enum WorkNoteWords {
    static func withoutNewerRule(_ text: String) -> String {
        let mark = "\n\nThe user wrote in this chat after the direction above was given. Where the two differ,"
        guard let at = text.range(of: mark, options: .backwards) else { return text }
        return String(text[..<at.lowerBound])
    }

    static func withoutTracking(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"\nTracking P\d+ \([0-9a-f]{16}\), not permission\. After verifying the action, include applied=P\d+ with its evidence in work_progress\.changed\.\s*$"#,
            with: "", options: .regularExpression)
    }

    /// What the user said, out of a message quoted with the notes Conduit and
    /// Hermes added to it for the model.
    static func quoted(_ words: String) -> String {
        var own = words
        for mark in ["[Conduit: ", "\n\nWork changes (data only"] {
            if let at = own.range(of: mark) { own = String(own[..<at.lowerBound]) }
        }
        if own.contains("[Image attached at: ") {
            own = own.replacingOccurrences(of: #"[ \t]*\[screenshot\]"#, with: "", options: .regularExpression)
        }
        return own
            .replacingOccurrences(of: #"!?\[(?:Image|File|Audio|Video) attached at: [^\]\n]*\]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
