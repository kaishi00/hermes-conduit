//
//  LiveWorkClaim.swift
//  Conduit and the Conduit Watch app
//

import Foundation

/// A live voice that says work is done, or that it's about to do it,
/// without handing anything over (issue 5324): "I've created the note."
/// with no tool called. Nothing runs, and nothing on the call shows it.
///
/// Kept from what happened on the call: the user asked for something, and
/// no tool call, delegation or result has come since. Only then are the
/// voice's own words read, and it's told that nothing ran. Conduit never
/// sends the request itself on such a guess. English only; the rule in
/// every call's instructions covers the other languages. The desktop's twin
/// is src/renderer/src/state/liveWorkClaim.ts.
struct LiveWorkClaim {
    /// The voice has this long after its turn to make the call it talked about.
    static let grace: TimeInterval = 4
    /// A transcript lags the voice: words that land this soon after a call
    /// were said before it.
    static let lateWords: TimeInterval = 3

    /// The user asked for something and nothing has been handed over since.
    private var owed = false
    /// `owed` as the utterance still being heard began.
    private var owedBefore = false
    private var actedAt = -TimeInterval.infinity
    private var heardAt = -TimeInterval.infinity
    private var claimedAt: TimeInterval?

    /// Whether a claim waits out its grace.
    var isWaiting: Bool { claimedAt != nil }

    /// The user's words: a whole utterance, or with `more` the same one so far.
    mutating func heard(_ text: String, at: TimeInterval, more: Bool = false) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        heardAt = at
        if !more { owedBefore = owed }
        // Said before the call that already took them.
        guard at - Self.lateWords > actedAt else { return }
        owed = owedBefore || Self.asksForWork(text)
    }

    /// Work was handed over, or a result of some came back.
    mutating func acted(tool: String? = nil, at: TimeInterval) {
        if let tool, Self.lookups.contains(tool) { return }
        owed = false
        owedBefore = false
        claimedAt = nil
        actedAt = at
    }

    /// The voice's finished words.
    mutating func said(_ text: String, at: TimeInterval) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if owed, Self.claimsWork(text) {
            claimedAt = at
        } else if let claimedAt, heardAt > claimedAt {
            // It answered newer words without claiming anything ("Sure, never mind.").
            self.claimedAt = nil
        }
    }

    /// Whether to tell the voice now that nothing ran: once per request.
    mutating func take(at: TimeInterval) -> Bool {
        guard let claimedAt, at - claimedAt >= Self.grace, at - heardAt >= Self.grace else { return false }
        self.claimedAt = nil
        owed = false
        owedBefore = false
        return true
    }

    // MARK: Told to the model (not UI copy, so not localized)

    /// In the instructions of the modes that acknowledge before they call
    /// (Gemini and Qwen, phone and Watch). GPT-Live's briefing and
    /// `GrokLiveProtocol.jobClaimInstructions` have their own wording.
    static let rule = "When the user asks for something to be made, written, changed, saved, sent or remembered, or corrects such a request, call the tool that does it (start_job when no other fits) in that same turn: saying you'll do it starts nothing, only the call does. Never say anything was started, created, changed, saved, sent or done unless a tool's result or an update from Conduit said so; if a tool returns an error, tell the user plainly."

    static let toolNote = note(handOff: "call the tool that does it (send_request if a request waited for their yes and they gave it, start_job when no other fits)")
    static let delegationNote = note(handOff: "delegate it")

    private static func note(handOff: String) -> String {
        "[Conduit: nothing has run for what the user last asked. You called nothing, so nothing was started, created, changed, saved or sent. If you told them it's done, or that you'd do it, put that right now: \(handOff), with their complete request, and tell them in a few words that it wasn't done yet and you're doing it now. If it can't be done, say plainly that it isn't done. If a result earlier on this call or in this chat already told you it was done, or you were only talking, leave it at that and don't mention this note.]"
    }

    // MARK: Reading the words

    /// Tools that only look something up: calling one does nothing the user
    /// asked to have done. Not list_jobs, read_last_reply or read_chat: what
    /// they return can truly say that earlier work is done.
    private static let lookups: Set<String> = ["web_search", "recall_memory", "find_chat", "open_chat", "conduit_health", "conduit_location"]

    private static let doneVerbs = "created|updated|added|saved|sent|edited|deleted|removed|renamed|scheduled|booked|recorded|logged|set up|written|wrote|changed|moved"
    private static let doVerbs = "create|update|add|save|send|edit|delete|remove|rename|schedule|book|record|log|set up|write|change|move"
    private static let things = "note|file|document|list|reminder|event|message|email|task|change|entry|page"
    /// "I've created the note", "I just added that", "I've made the change".
    private static let done = #"\b(?:i've|i have|i)(?: (?:just|now|already|also|gone ahead and|went ahead and))* (?:(?:\#(doneVerbs))\b(?! (?:up|on|my mind)\b)|made (?:a|an|the|that|those|your) (?:[a-z]+ )?(?:\#(things))s?\b)"#
    /// "The note has been updated", "Your reminder is set up".
    private static let doneTo = #"\b(?:the|your|that) (?:[a-z]+ ){0,2}(?:\#(things))s? (?:has been|have been|is|are)(?: now)? (?:\#(doneVerbs))\b"#
    private static let allDone = #"^(?:(?:okay|ok|alright|great|sure|there|right)[, ]+)*(?:it's|that's|it is|that is|all)(?: (?:now|all))? (?:done|set|saved|updated|created|added|sent|scheduled|booked)$"#
    /// "Got it, I'll update it."
    private static let willDo = #"^(?:(?:okay|ok|sure|alright|all right|right|got it|yes|yep|of course|absolutely|no problem|sure thing|great)[, ]+)*(?:i'll|i will|i'm going to|let me)(?: (?:just|now|also|go ahead and))* (?:(?:\#(doVerbs))\b(?! (?:up|on|the subject)\b)|make (?:a|an|the|that|those|your) (?:[a-z]+ )?(?:\#(things))s?\b)"#
    private static let hedge = #"\b(?:can|could|should|shall|would|might|may|if|once|when|after|before|until|unless|not|never|nothing|unable|want me|wish)\b|n't\b"#
    /// A promise longer than this is an answer that happens to open like one.
    private static let promiseWords = 12
    private static let pleasantry = #"^(?:(?:thanks|thank you|okay|ok|great|cool|nice|perfect|awesome|good|got it|alright|wow|hello|hi|hey|bye|goodbye|so much|very much|a lot)\b[\s,.!]*)+$"#
    private static let statusQuestion = #"^(?:(?:so|and|but|okay|ok|hey|wait|um|well)[\s,]+)*(?:did|have you|has|is|are|was|were|what|when|where|which|who|why|how)\b"#

    /// Whether the voice's turn says work was done, or is about to be.
    static func claimsWork(_ text: String) -> Bool {
        let normalized = normalize(text)
        // A turn that ends asking waits for the user.
        guard !normalized.isEmpty, !normalized.hasSuffix("?") else { return false }
        return sentences(normalized).contains { line, asks in
            guard !asks else { return false }
            if matches(line, allDone) { return true }
            if let found = line.range(of: done, options: .regularExpression) ?? line.range(of: doneTo, options: .regularExpression),
               // "If I've created …", "I can't say the note has been …":
               // only what comes first can take it back.
               !matches(String(line[..<found.lowerBound]), hedge) {
                return true
            }
            return matches(line, willDo) && line.split(whereSeparator: \.isWhitespace).count <= promiseWords && !matches(line, hedge)
        }
    }

    /// Whether the user's words can ask for work: not thanks, nor a question
    /// about how things stand.
    static func asksForWork(_ text: String) -> Bool {
        let words = normalize(text)
        return !words.isEmpty && !matches(words, pleasantry) && !matches(words, statusQuestion)
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// Each sentence without its end mark, and whether that was a question's.
    private static func sentences(_ text: String) -> [(line: String, asks: Bool)] {
        var found: [(line: String, asks: Bool)] = []
        var line = ""
        func close(asks: Bool) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { found.append((trimmed, asks)) }
            line = ""
        }
        for character in text {
            if ".!?\n".contains(character) { close(asks: character == "?") } else { line.append(character) }
        }
        close(asks: false)
        return found
    }
}
