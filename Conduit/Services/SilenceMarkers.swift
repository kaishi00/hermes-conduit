import Foundation

/// Hermes' silence markers: a reply that is only `[SILENT]` (or `NO_REPLY`,
/// and the rest of `LIVE_GATEWAY_SILENT_MARKERS`) is the model saying it has
/// nothing to tell the user, as a Bot Chat's work update often is. The same
/// rule as Hermes' `gateway/response_filters.py` (0.23): case and inner
/// spaces don't matter, stray punctuation at the edges (`*[SILENT]*`,
/// `.NO_REPLY`) doesn't either, and a marker on its own last line after a
/// real reply is dropped from it. A marker inside a sentence is prose. One a
/// reply opens with is dropped too, and what follows kept: told to answer only
/// `[SILENT]`, a model still adds a line (`[SILENT] The build is
/// running.`).
enum SilenceMarkers {
    static let markers: Set<String> = [
        "[SILENT]", "SILENT", "NO_REPLY", "NO REPLY", "[静默]", "静默", "[沉默]", "沉默"
    ]

    /// Longer than any marker could be, even with stray punctuation.
    static let lengthCap = 64

    /// Whether `text` is exactly a silence marker (`is_intentional_silence_response`).
    static func isMarker(_ text: String) -> Bool {
        candidates(text).contains { markers.contains($0) }
    }

    /// `text` without a marker that closes a real reply on its own line
    /// (`strip_trailing_silence_marker`). A bare marker comes back as it is:
    /// `isMarker` decides that one.
    static func strippingTrailingMarker(_ text: String) -> String {
        let (head, tail) = splitTrailingLine(text)
        return !trimmed(head).isEmpty && isMarker(tail) ? head : text
    }

    /// What a finished reply shows: nothing for a bare marker, else the
    /// reply without one it opens or closes with.
    static func shown(_ text: String) -> String {
        if isMarker(text) { return "" }
        let rest = String(text[leadingMarkerEnd(in: text)...])
        return isMarker(rest) ? "" : strippingTrailingMarker(rest)
    }

    /// Where `text` goes on after a bracketed marker it opens with: after
    /// punctuation, on a new line or as a sentence of its own, as often as it's
    /// repeated. Its start when it opens with none. One the sentence goes on from (`[SILENT] is what I
    /// answer`) is prose, and a Markdown link's label is no marker.
    static func leadingMarkerEnd(in text: String) -> String.Index {
        text.range(of: leadingMarker, options: .regularExpression)?.upperBound ?? text.startIndex
    }

    private static let leadingMarker = #"^(?:\s*\[(?:[Ss][Ii][Ll][Ee][Nn][Tt]|静默|沉默)\](?:\s*\n\s*|[^\S\n]*(?:[–—。]+|\.+(?=\s)|[:：](?!\s*\S*://)|-+(?=\s))\s*|[^\S\n]+(?=[\p{Lu}\p{N}*`"“(]|\[(?:[Ss][Ii][Ll][Ee][Nn][Tt]|静默|沉默)\]|\[[^\]\n]+\]\()))+"#

    /// The same from `start` on, as an index of `text`.
    static func leadingMarkerEnd(in text: String, from start: String.Index) -> String.Index {
        let rest = String(text[start...])
        return text.index(start, offsetBy: rest.distance(from: rest.startIndex, to: leadingMarkerEnd(in: rest)))
    }

    /// Whether streamed `text` opens with markers and only what comes next
    /// tells what follows them: a bracket still open or just closed (another
    /// marker, a link or prose), or a colon and what may be a link's address.
    static func awaitsMore(_ text: String) -> Bool {
        text.range(of: undecided, options: .regularExpression) != nil
    }

    private static let undecided = #"^(?:\s*\[(?:[Ss][Ii][Ll][Ee][Nn][Tt]|静默|沉默)\])+(?:[^\S\n]+\[[^\]\n]{0,300}\]?|[^\S\n]*[:：]\s*(?:[A-Za-z][A-Za-z0-9+.-]{0,30}(?::/?)?)?)$"#

    /// Whether streamed `text` could still become a marker (`is_partial_silence_marker`).
    /// `holdingPunctuation` also holds stray punctuation alone, which a
    /// marker could still follow (`*`, then `[SILENT]*`): Hermes lets it go.
    static func couldBecomeMarker(_ text: String, holdingPunctuation: Bool = false) -> Bool {
        if holdingPunctuation, isPunctuationOnly(text) { return true }
        return candidates(text).contains { candidate in
            !candidate.isEmpty && markers.contains { $0.hasPrefix(candidate) }
        }
    }

    private static func isPunctuationOnly(_ text: String) -> Bool {
        let stripped = trimmed(text)
        let length = stripped.unicodeScalars.count
        return length > 0 && length <= lengthCap && trimmed(strippingEdgePunctuation(stripped)).isEmpty
    }

    fileprivate static func isBlank(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    // MARK: - Hermes' helpers

    private static func candidates(_ text: String) -> [String] {
        let stripped = trimmed(text)
        let length = stripped.unicodeScalars.count
        guard length > 0, length <= lengthCap else { return [] }
        let depunctuated = trimmed(strippingEdgePunctuation(stripped))
        let forms = depunctuated == stripped ? [stripped] : [stripped, depunctuated]
        return forms.map(canonical)
    }

    private static func canonical(_ text: String) -> String {
        text.uppercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Square brackets stay, so a malformed `[SILENT` can't become `SILENT`.
    private static func isEdgePunctuation(_ scalar: Unicode.Scalar) -> Bool {
        scalar != "[" && scalar != "]" && CharacterSet.punctuationCharacters.contains(scalar)
    }

    private static func strippingEdgePunctuation(_ text: String) -> String {
        var scalars = text.unicodeScalars[...]
        while let first = scalars.first, isEdgePunctuation(first) { scalars = scalars.dropFirst() }
        while let last = scalars.last, isEdgePunctuation(last) { scalars = scalars.dropLast() }
        return String(String.UnicodeScalarView(scalars))
    }

    fileprivate static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func trimmingTrailing(_ text: String) -> String {
        var scalars = text.unicodeScalars[...]
        while let last = scalars.last, CharacterSet.whitespacesAndNewlines.contains(last) {
            scalars = scalars.dropLast()
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// `(head, last line)` with trailing blank space ignored; head is "" for
    /// one line. Head is always a prefix of `text`.
    private static func splitTrailingLine(_ text: String) -> (head: String, tail: String) {
        let scalars = Array(trimmingTrailing(text).unicodeScalars)
        guard let newline = scalars.lastIndex(of: "\n") else {
            return ("", String(String.UnicodeScalarView(scalars)))
        }
        let head = String(String.UnicodeScalarView(scalars[..<newline]))
        let tail = String(String.UnicodeScalarView(scalars[(newline + 1)...]))
        return (trimmingTrailing(head), tail)
    }
}

/// Hermes' `SilenceMarkerStreamHold`, per chat, for every reply stream the
/// app reads. Hermes holds a Bot Chat's deltas on its own dashboard, but the
/// session authority (gateway-hosted chats, Hermes 0.23) streams them as the
/// model writes them and ends the turn with an empty reply, so a bare
/// `[SILENT]` streamed into the chat and stayed there as the reply (issue
/// 2700). Held here, a marker is never shown, spoken or counted, on any
/// surface, and text that turns out not to be one arrives in full.
struct SilenceMarkerStreamFilter {
    /// One chat's reply as it streams. Only its end is read on each delta,
    /// as far back as a marker could reach, so a long reply costs no more
    /// per delta than a short one.
    private struct Hold {
        var buffer = ""
        /// UTF-8 bytes of `buffer` already passed on, or left out at its start.
        var sent = 0
        var hasReleased = false
        /// Non-blank scalars in `buffer`, and where the first one starts.
        var nonBlank = 0
        var firstNonBlank: Int?

        mutating func feed(_ delta: String) -> String {
            var offset = buffer.utf8.count
            for scalar in delta.unicodeScalars {
                if !SilenceMarkers.isBlank(scalar) {
                    if firstNonBlank == nil { firstNonBlank = offset }
                    nonBlank += 1
                }
                offset += UTF8.width(scalar)
            }
            buffer += delta
            // Blank space alone waits for what it leads to.
            if firstNonBlank == nil { return "" }
            if mayBeOneMarker, SilenceMarkers.couldBecomeMarker(buffer, holdingPunctuation: true) { return "" }
            // However long: a marker's own length says nothing of what follows it.
            if !hasReleased, SilenceMarkers.awaitsMore(buffer)
                || SilenceMarkers.couldBecomeMarker(afterLeadingMarker, holdingPunctuation: true) { return "" }
            if let last = lastLine(), last.headIsText,
               SilenceMarkers.couldBecomeMarker(last.tail, holdingPunctuation: true) {
                return release(upTo: last.headEnd)
            }
            return release(upTo: buffer.utf8.count)
        }

        mutating func finish() -> String {
            if mayBeOneMarker, SilenceMarkers.isMarker(buffer) { return "" }
            if !hasReleased, SilenceMarkers.isMarker(afterLeadingMarker) { return "" }
            if let last = lastLine(), last.headIsText, SilenceMarkers.isMarker(last.tail) {
                return release(upTo: last.headEnd)
            }
            return release(upTo: buffer.utf8.count)
        }

        /// What follows a marker the reply opens with, "" when it opens with none.
        private var afterLeadingMarker: String {
            let start = SilenceMarkers.leadingMarkerEnd(in: buffer)
            return start > buffer.startIndex ? String(buffer[start...]) : ""
        }

        /// Short enough, blank space aside, to be a marker on its own.
        private var mayBeOneMarker: Bool { nonBlank <= SilenceMarkers.lengthCap }

        /// The reply's last line (trailing blank space ignored), where the
        /// text before it ends (its own trailing blank space left out), and
        /// whether that text has words. Read from the end, and given up
        /// once the line is longer than a marker could be: nil then, or for
        /// a reply of one line.
        private func lastLine() -> (tail: String, headEnd: Int, headIsText: Bool)? {
            let scalars = buffer.unicodeScalars
            var end = scalars.endIndex
            while end > scalars.startIndex {
                let before = scalars.index(before: end)
                guard SilenceMarkers.isBlank(scalars[before]) else { break }
                end = before
            }
            var cursor = end
            var lineNonBlank = 0
            while cursor > scalars.startIndex {
                let before = scalars.index(before: cursor)
                let scalar = scalars[before]
                if scalar == "\n" {
                    var headEnd = before
                    while headEnd > scalars.startIndex {
                        let prior = scalars.index(before: headEnd)
                        guard SilenceMarkers.isBlank(scalars[prior]) else { break }
                        headEnd = prior
                    }
                    let headEndOffset = buffer.utf8.distance(from: buffer.utf8.startIndex, to: headEnd)
                    return (String(buffer[cursor..<end]), headEndOffset, (firstNonBlank ?? .max) < headEndOffset)
                }
                if !SilenceMarkers.isBlank(scalar) {
                    lineNonBlank += 1
                    if lineNonBlank > SilenceMarkers.lengthCap { return nil }
                }
                cursor = before
            }
            return nil
        }

        /// Nothing is released while the reply could still be a bare marker,
        /// so by the first release what follows one it opens with is known.
        private mutating func release(upTo end: Int) -> String {
            if !hasReleased {
                let start = SilenceMarkers.leadingMarkerEnd(in: buffer)
                sent = buffer.utf8.distance(from: buffer.utf8.startIndex, to: start)
                hasReleased = end > sent
            }
            guard end > sent else { return "" }
            let utf8 = buffer.utf8
            let from = utf8.index(utf8.startIndex, offsetBy: sent)
            let to = utf8.index(utf8.startIndex, offsetBy: end)
            sent = end
            return String(buffer[from..<to])
        }
    }

    private var holds: [String: Hold] = [:]

    /// The events to deliver for `event`: none for a held delta, the held
    /// rest ahead of whatever ends a segment, and a turn's interim or final
    /// text without a marker.
    mutating func filter(_ event: StreamEvent) -> [StreamEvent] {
        switch event {
        case .messageStart(let sessionId):
            holds[sessionId] = nil
            return [event]
        case .messageDelta(let sessionId, let text):
            var hold = holds[sessionId] ?? Hold()
            let shown = hold.feed(text)
            holds[sessionId] = hold
            return shown.isEmpty ? [] : [.messageDelta(sessionId: sessionId, text: shown)]
        case .messageInterim(let sessionId, let text, let alreadyStreamed):
            let shown = SilenceMarkers.shown(text)
            guard !SilenceMarkers.trimmed(shown).isEmpty else {
                holds[sessionId] = nil
                return []
            }
            // What the segment held that never became a marker streams
            // first: voice and read aloud speak an already streamed
            // interim from its deltas, not from its text.
            return endSegment(sessionId)
                + [.messageInterim(sessionId: sessionId, text: shown, alreadyStreamed: alreadyStreamed)]
        case .messageComplete(let sessionId, let messageId, let content, let reasoning, let alreadyShown):
            let rest = endSegment(sessionId)
            let completed = StreamEvent.messageComplete(
                sessionId: sessionId, messageId: messageId, content: content.map(SilenceMarkers.shown),
                reasoning: reasoning, alreadyShown: alreadyShown
            )
            return rest + [completed]
        case .toolStart(let sessionId, _, _, _, _),
             .messageError(let sessionId, _),
             .messageInterrupted(let sessionId):
            return endSegment(sessionId) + [event]
        default:
            return [event]
        }
    }

    /// Releases what a segment held that never became a marker.
    private mutating func endSegment(_ sessionId: String) -> [StreamEvent] {
        guard var hold = holds.removeValue(forKey: sessionId) else { return [] }
        let rest = hold.finish()
        return rest.isEmpty ? [] : [.messageDelta(sessionId: sessionId, text: rest)]
    }

    mutating func reset() {
        holds = [:]
    }
}
