//
//  VoicePromptText.swift
//  Conduit
//
//  A live call's request carries text written for Hermes: the brief a job's
//  first message opens with, the call's recent lines, the user's words beside
//  a request the voice model wrote, and the latest turns of the chat a side
//  chat's call started in. The chat shows the request alone. Hermes gets,
//  and its stored row keeps, all of it (`ChatMessage.rawContent`). Conduit
//  for desktop cuts the same text (its state/text.ts).
//

import Foundation

enum VoicePromptText {
    /// Who begins a line of the recent conversation, or of a chat's latest turns.
    static let speakers = ["User: ", "User (handled separately): ", "Assistant: "]
    /// How a call's words in a chat begin (`threadTurnText`).
    private static let voiceMark = "(voice) "

    /// Before a message, or before one Hermes joined to another in one row: a
    /// job's first message (`VoiceBackgroundJobSupervisor.jobPrompt`), and a Watch
    /// call's later ones (the plugin's WATCH_JOB_NEXT_PROMPT).
    private static let brief = expression(
        #"(?:\A\s*|\n\n)\[(?:Background job started from a|The next request from the same) Conduit voice conversation\.[^\]]*\]\s*"#
    )

    /// The line each block opens with, after a blank one: group 1 is the
    /// user's words (`VoiceRequestWords.marker`), a line for each thing they
    /// said; the others hold speakers' lines, the call's recent ones
    /// (`WatchBridgeDelegation.contextMarker`) or, in group 2, the latest
    /// turns of the chat a side chat's call started in
    /// (`VoiceBackgroundJobSupervisor.sideChatContextBlock`).
    private static let block = expression(
        #"\n\n\[(?:(The user's own words on the call since their last request, as transcribed\.[^\]\n]*)|Recent voice conversation, for context only\.[^\]\n]*|(This call (?:started in|was placed by) [^\n]*, for context only:))\](?:\n|\z)"#
    )

    /// What leads the user's answer to "send this?" when it goes with the
    /// request (`GPTLiveDelegationBridge.adding`): their words for Hermes
    /// too, up to the quote that ends the text or a paragraph.
    static let askedLead = "When asked whether to send this, the user said: \""
    private static let asked = expression(
        #"\n\nWhen asked whether to send this, the user said: "[\s\S]*?"(?=\n\n|\z)"#
    )

    private static func expression(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern)
    }

    /// A sent message without the text above. Words that follow a block (a
    /// follow-up said while the request waited, another message Hermes
    /// joined to it) stay, and text without any of it comes back as it is.
    static func shown(_ text: String) -> String {
        guard text.contains("Conduit voice conversation.") || text.contains("\n\n[")
            || text.contains(askedLead) else { return text }
        var visible = text
        while let match = first(brief, in: visible, from: visible.startIndex) {
            // One that opens the text leaves nothing; a later one, the
            // blank line that sets its message apart.
            let opens = visible[..<match.range.lowerBound].allSatisfy(\.isWhitespace)
            visible.replaceSubrange(match.range, with: opens ? "" : "\n\n")
        }
        while let match = first(asked, in: visible, from: visible.startIndex) {
            visible.removeSubrange(match.range)
        }
        var from = visible.startIndex
        while let match = first(block, in: visible, from: from) {
            let rest = visible[match.range.upperBound...]
            let end: String.Index
            if match.holds == .userWords, !rest.isEmpty {
                end = rest.range(of: "\n\n")?.lowerBound ?? visible.endIndex
            } else if speakers.contains(where: { rest.hasPrefix($0) }) {
                end = contextEnd(in: rest, ofChatTurns: match.holds == .chatTurns)
            } else {
                // Not a block Conduit wrote: somebody quoting its first line.
                from = match.range.upperBound
                continue
            }
            // Indices don't outlive a change to the string.
            let kept = visible.distance(from: visible.startIndex, to: match.range.lowerBound)
            visible.removeSubrange(match.range.lowerBound..<end)
            from = visible.index(visible.startIndex, offsetBy: kept)
        }
        guard visible != text else { return text }
        let trimmed = visible.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? text : trimmed
    }

    /// Where the speakers' lines `rest` opens with end: at the first blank
    /// line no speaker's line follows (their words can hold blank lines
    /// too), and always before another block or another of the call's
    /// messages. A chat's latest turns run to one of those: nothing of the
    /// call's is said after them, and a written reply's paragraphs would
    /// read as the user's.
    static func contextEnd(in rest: Substring, ofChatTurns: Bool = false) -> String.Index {
        var lines = rest
        if let next = rest.range(of: "\n\n" + voiceMark) { lines = lines[..<next.lowerBound] }
        let whole = String(lines)
        if let next = first(block, in: whole, from: whole.startIndex) {
            lines = lines.prefix(whole.distance(from: whole.startIndex, to: next.range.lowerBound))
        }
        if ofChatTurns { return lines.endIndex }
        var search = lines.startIndex..<lines.endIndex
        while let blank = lines.range(of: "\n\n", range: search) {
            let after = lines[blank.upperBound...]
            if !after.split(separator: "\n").contains(where: { line in speakers.contains(where: { line.hasPrefix($0) }) }) {
                return blank.lowerBound
            }
            search = blank.upperBound..<lines.endIndex
        }
        return lines.endIndex
    }

    /// The first words of each text above, for a line that can be cut anywhere.
    private static let openings = [
        "[Background job started from a Conduit voice conversation.",
        "[The next request from the same Conduit voice conversation.",
        "[Recent voice conversation, for context only.",
        "[The user's own words on the call since their last request, as transcribed.",
        "[This call started in the chat",
        "[This call was placed by ",
    ]
    /// Fewer letters than this of an opening at a cut line's end are left:
    /// they could be anything the user wrote.
    private static let openingMinimum = 7
    /// The least of `askedLead`, plain words, that a cut line's end must hold.
    private static let askedOpening = "When asked whether"

    /// A chat list's line or a chat's title, which Hermes folds onto one
    /// line and cuts anywhere, without the text above. Empty when all of it
    /// was a job's brief.
    static func line(_ text: String) -> String {
        guard text.contains("[") || text.contains(askedOpening) else { return text }
        var visible = text
        for opening in openings.prefix(2) where visible.drop(while: \.isWhitespace).hasPrefix(opening) {
            guard let close = visible.firstIndex(of: "]") else { return "" }
            visible = String(visible[visible.index(after: close)...])
        }
        // One before a message Hermes joined to another, up to its bracket.
        for opening in openings.prefix(2) {
            while let at = visible.range(of: " " + opening) {
                guard let close = visible[at.upperBound...].firstIndex(of: "]") else {
                    visible = String(visible[..<at.lowerBound])
                    break
                }
                visible.removeSubrange(at.lowerBound...close)
            }
        }
        for opening in openings.dropFirst(2) + [askedLead] {
            for space in [" ", "\n"] {
                if let cut = visible.range(of: space + opening) { visible = String(visible[..<cut.lowerBound]) }
            }
        }
        if let last = visible.lastIndex(of: "["),
           last == visible.startIndex || visible[visible.index(before: last)].isWhitespace {
            let tail = uncut(visible[last...])
            if tail.count >= openingMinimum, openings.contains(where: { $0.hasPrefix(tail) }) {
                visible = String(visible[..<last])
            }
        }
        if let last = visible.range(of: " " + askedOpening, options: .backwards),
           askedLead.hasPrefix(uncut(visible[visible.index(after: last.lowerBound)...])) {
            visible = String(visible[..<last.lowerBound])
        }
        return visible == text ? text : visible.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A cut line's end without the dots that say it was cut.
    private static func uncut(_ end: Substring) -> String {
        var tail = String(end)
        while let last = tail.last, last == "…" || last == "." || last.isWhitespace { tail.removeLast() }
        return tail
    }

    private enum Held { case userWords, chatTurns, callLines }

    private static func first(
        _ expression: NSRegularExpression?, in text: String, from start: String.Index
    ) -> (range: Range<String.Index>, holds: Held)? {
        guard let match = expression?.firstMatch(in: text, range: NSRange(start..<text.endIndex, in: text)),
              let range = Range(match.range, in: text) else { return nil }
        func has(_ group: Int) -> Bool {
            match.numberOfRanges > group && match.range(at: group).location != NSNotFound
        }
        return (range, has(1) ? .userWords : has(2) ? .chatTurns : .callLines)
    }
}

extension ChatMessage {
    /// A row made here from the text sent to Hermes, showing what its stored
    /// row will: a call's request without the text written for Hermes.
    func showingVoiceRequest() -> ChatMessage {
        let shown = VoicePromptText.shown(content)
        guard shown != content else { return self }
        var copy = self
        copy.rawContent = rawContent ?? content
        copy.content = shown
        return copy
    }
}
