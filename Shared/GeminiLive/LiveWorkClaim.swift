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
/// nothing was handed over since. Only then are the voice's own words read,
/// and it's told that nothing ran. Conduit never sends the request itself on
/// such a guess. English only; the rule in every call's instructions covers
/// the other languages. The desktop's twin is
/// src/renderer/src/state/liveWorkClaim.ts.
struct LiveWorkClaim {
    /// The voice has this long after its turn to make the call it talked about.
    static let grace: TimeInterval = 4
    /// A transcript lags the voice: how long after a call or a reply words
    /// said before it can still come in.
    static let lateWords: TimeInterval = 3
    /// What Conduit told the voice is what its next reply is about, if that
    /// comes this soon.
    static let toldWindow: TimeInterval = 30

    /// The user asked for something and nothing has been handed over since.
    private var owed = false
    /// `owed` as the utterance still being heard began.
    private var owedBefore = false
    /// The utterance still being heard went with a call already.
    private var taken = false
    /// A call came before any words of the user's: theirs are still on
    /// their way.
    private var wordsDue = false
    private var heardSinceReply = false
    private var actedSinceReply = false
    private var actedAt = -TimeInterval.infinity
    private var heardAt = -TimeInterval.infinity
    /// When the utterance last heard began: its later pieces are no newer
    /// words.
    private var startedAt = -TimeInterval.infinity
    private var toldAt = -TimeInterval.infinity
    private var notedAt = -TimeInterval.infinity
    private var claimedAt: TimeInterval?
    /// The reply that made the claim.
    private var claim = ""
    /// A claim in a reply that came before the words it answers.
    private var earlyClaimAt: TimeInterval?

    /// Whether a claim waits out its grace.
    var isWaiting: Bool { claimedAt != nil }

    /// The user's words: a whole utterance, or with `more` the same one so
    /// far. `answering`: see `wants`.
    mutating func heard(_ text: String, at: TimeInterval, more: Bool = false, answering: Bool = false) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let justActed = at - Self.lateWords <= actedAt
        if !more {
            owedBefore = owed
            taken = wordsDue && justActed
            wordsDue = false
            startedAt = at
        }
        heardAt = at
        heardSinceReply = true
        // One utterance isn't split: its last words went with the call too,
        // however late they come in.
        if taken { return }
        let wanted = Self.wants(text, answering: answering)
        if wanted == .calledOff { claimedAt = nil }
        // The next reply is about this request, not about what Conduit said
        // before it.
        if wanted == .work { toldAt = -.infinity }
        owed = wanted == .work || (wanted == .nothing && owedBefore)
        if wanted == .work, let earlyClaimAt, at - Self.lateWords <= earlyClaimAt { claimedAt = earlyClaimAt }
        earlyClaimAt = nil
        // Heard whole, it asked for nothing after all.
        if !owed { claimedAt = nil }
    }

    /// The voice called a tool or delegated.
    mutating func acted(tool: String? = nil, at: TimeInterval) {
        if let tool, Self.onlyLooksUp(tool: tool) { return }
        wordsDue = !owed && !heardSinceReply
        settled(at: at)
    }

    /// Conduit carried out the user's words itself.
    mutating func settled(at: TimeInterval) {
        owed = false
        owedBefore = false
        taken = true
        claimedAt = nil
        earlyClaimAt = nil
        actedAt = at
        actedSinceReply = true
    }

    /// Conduit told the voice something (a result, news): its next reply is
    /// about that, and may truly say work is done.
    mutating func told(at: TimeInterval) {
        toldAt = at
    }

    /// The voice's words, once it finished or was cut off.
    mutating func said(_ text: String, at: TimeInterval) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let aboutNews = at - toldAt <= Self.toldWindow
        toldAt = -.infinity
        let claims = !aboutNews && Self.claimsWork(text)
        earlyClaimAt = nil
        let earlier = claim
        if claims { claim = text }
        if claims, owed {
            claimedAt = at
        } else if claims, !heardSinceReply, !actedSinceReply {
            earlyClaimAt = at
        } else if let claimedAt, !aboutNews {
            let said = Self.sentences(text)
            // It answered newer words without claiming anything, took it
            // back, or asks about it.
            if startedAt > claimedAt || said.contains(where: { Self.takesBack($0.line, claim: earlier) }) || Self.asksBack(said) {
                self.claimedAt = nil
            }
        }
        heardSinceReply = false
        actedSinceReply = false
    }

    /// Whether to tell the voice now that nothing ran: once per request.
    mutating func take(at: TimeInterval) -> Bool {
        guard let claimedAt, at - claimedAt >= Self.grace, at - heardAt >= Self.grace else { return false }
        self.claimedAt = nil
        owed = false
        owedBefore = false
        notedAt = at
        return true
    }

    /// The note never reached the voice: it's due again, unless the call
    /// moved on.
    mutating func notSent(at: TimeInterval) {
        guard actedAt < notedAt, heardAt < notedAt else { return }
        owed = true
        claimedAt = at
    }

    // MARK: Told to the model (not UI copy, so not localized)

    /// In the instructions of the modes that acknowledge before they call
    /// (Gemini and Qwen, phone and Watch). GPT-Live's briefing and
    /// `GrokLiveProtocol.jobClaimInstructions` have their own wording.
    static let rule = "When the user asks for work on their own things (something to create, change, save, send or remember beyond this conversation), or corrects such a request, call the tool that does it (start_job when no other fits) in that same turn; what you can simply say aloud, like a joke or an idea, needs no tool. Saying you'll do it starts nothing, only the call does. Never say anything was started, created, changed, saved, sent or done unless a tool's result or an update from Conduit said so; if a tool returns an error, tell the user plainly."

    static let toolNote = note(handOff: "call the tool that does it (send_request if a request waited for their yes and they gave it, start_job when no other fits)")
    static let delegationNote = note(handOff: "delegate it (an approval or question that waits is separate: only its own marker answers that)")

    private static func note(handOff: String) -> String {
        "[Conduit: nothing has run for what the user last asked. You called nothing, so nothing was started, created, changed, saved or sent. If you told them it's done, or that you'd do it, put that right now: \(handOff), with their complete request, and tell them in a few words that it wasn't done yet and you're doing it now. If it can't be done, say plainly that it isn't done. If they called it off, if a result earlier on this call or in this chat already told you it was done, or if you were only talking, leave it at that and don't mention this note.]"
    }

    // MARK: Reading the words

    /// Tools that only look something up: calling one does nothing the user
    /// asked to have done. A tool with an effect, however small (a card on
    /// the screen, asking first), can make "I've added it" true, so it
    /// counts. So do list_jobs, read_last_reply and read_chat: what they
    /// return can say that earlier work is done.
    private static let lookups: Set<String> = ["web_search", "recall_memory", "find_chat", "open_chat"]

    /// Whether a tool only looks something up. What the host lists
    /// (/voice-tools) starts with "conduit_", and a call only reads it (the
    /// plugin's VOICE_ACTIONS). The phone's own tools (phone_add, maps,
    /// present_confirm) act, and aren't named so.
    static func onlyLooksUp(tool: String) -> Bool {
        lookups.contains(tool) || tool.hasPrefix("conduit_")
    }

    /// The lookups as GPT-Live marks them on a delegation. The host's reads
    /// aren't here: their markers come from it (VoiceHostTool.marked).
    static func isLookup(delegation text: String) -> Bool {
        matches(text.lowercased(), #"^\s*(?:look\s*-?\s*up\s*:|find\s+(?:a\s+|the\s+|my\s+)?chats?\s*:|open\s+(?:the\s+|my\s+)?(?:chats?|conversations?)\b)"#)
    }

    private static let doneVerbs = "created|updated|added|saved|sent|edited|deleted|removed|renamed|scheduled|booked|recorded|logged|set up|changed|moved"
    private static let doVerbs = "create|update|add|save|send|edit|delete|remove|rename|schedule|book|record|log|set up|change|move"
    private static let things = "note|file|document|list|reminder|event|message|email|task|change|entry|page"
    private static let the = "(?:a|an|the|that|those|this|your) (?:[a-z]+ ){0,2}"
    /// Not things to make: idioms, and what the voice can simply say, unless
    /// it goes somewhere ("a song to the playlist").
    private static let notThings = #"(?! (?:up|on|my mind|the subject|the channel|(?:a|an|the|another|some) (?:[a-z-]+ ){0,2}(?:joke|poem|story|riddle|song|haiku|limerick|rhyme|idea)s?(?! (?:to|in|on|list|note|file)\b))\b)"#
    /// "I've created the note", "I just added that", "I've made the change".
    private static let done = #"\b(?:i've|i have|i)(?: (?:just|now|already|also|gone ahead and|went ahead and))* (?:(?:\#(doneVerbs))\b\#(notThings)|(?:made|written|wrote) \#(the)(?:\#(things))s?\b)"#
    /// "The note has been updated", "Your reminder is set up".
    private static let doneTo = #"\b(?:the|your|that) (?:[a-z]+ ){0,2}(?:\#(things))s? (?:has been|have been|is|are)(?: now)? (?:\#(doneVerbs)|written)\b"#
    private static let allDone = #"^(?:(?:okay|ok|alright|great|sure|there|right)[, ]+)*(?:it's|that's|it is|that is|all)(?: (?:now|all))? (?:done|set|saved|updated|created|added|sent|scheduled|booked)$"#
    /// "Got it, I'll update it.": an opener, then the promise.
    private static let opener = #"^(?:(?:okay|ok|sure|alright|all right|right|got it|yes|yep|of course|absolutely|no problem|sure thing|great)[, ]+)*"#
    private static let promise = #"(?:i'll|i will|i'm going to|let me)(?: (?:just|now|also|go ahead and))* (?:(?:\#(doVerbs))\b\#(notThings)|(?:make|write) \#(the)(?:\#(things))s?\b|write (?:that|this|it) down\b)"#
    private static let hedge = #"\b(?:can|could|should|shall|would|might|may|if|once|when|after|before|until|unless|not|never|nothing|unable|want me|wish)\b|n't\b"#
    /// A promise longer than this is an answer that happens to open like one.
    private static let promiseWords = 12
    /// "Actually, I haven't created it yet."
    private static let takenBack = #"\b(?:haven't|have not|hasn't|has not|didn't|did not)(?: (?:actually|really|yet|been))* (?:\#(doneVerbs)|\#(doVerbs)|done|do|made|make|written|write)\b|\bnot yet\b|\b(?:isn't|wasn't|not) done\b"#
    /// A question that only closes a reply: it doesn't put the work to the user.
    private static let closingQuestion = #"\b(?:anything|something|what) else\b"#
    private static let pleasantry = #"^(?:(?:thanks|thank you|okay|ok|great|cool|nice|perfect|awesome|good|got it|alright|wow|hello|hi|hey|bye|goodbye|so much|very much|a lot)\b[\s,.!]*)+$"#
    private static let statusQuestion = #"^(?:(?:so|and|but|okay|ok|hey|wait|um|uh|er|hmm|oh|well)[\s,.…]+)*(?:did|have you|has|is|are|was|were|what|when|where|which|who|why|how)\b"#
    private static let lead = #"(?:(?:and|then|also|please|now|okay|ok|so|instead|just|actually|yes|no|can you|could you|would you|will you|go ahead and|i want you to|i need you to)[\s,]+)*"#
    private static let order = #"^\#(lead)(?:\#(doVerbs)|make|put|write|tell|text|email|call|remind|remember)\b"#
    /// An order for what is already under discussion: it can answer a
    /// question that waits.
    private static let orderForIt = #"^\#(lead)[a-z]+ (?:it|that|this)$"#
    private static let calledOff = #"^\#(lead)(?:never ?mind|forget (?:it|that|about it|about that)|cancel (?:it|that)$|scratch that|leave it$|don't bother|(?:don't|do not) (?:\#(doVerbs)|do|make|write)\b)"#

    /// Whether the voice's words say work was done, or is about to be.
    static func claimsWork(_ text: String) -> Bool {
        let said = sentences(text)
        let waits = asksBack(said)
        return said.indices.contains { index in
            let line = said[index].line
            if said[index].asks || said[(index + 1)...].contains(where: { takesBack($0.line, claim: line) }) { return false }
            if matches(line, allDone) { return true }
            if let found = line.range(of: done, options: .regularExpression) ?? line.range(of: doneTo, options: .regularExpression),
               // "If I've created …", "I can't say the note has been …":
               // only what comes first can take it back.
               !matches(String(line[..<found.lowerBound]), hedge) {
                return true
            }
            // "I'll send it to Alex. Is that right?" waits for the answer.
            guard !waits, matches(line, opener + promise), !matches(line, hedge),
                  let start = line.range(of: promise, options: .regularExpression)?.lowerBound else { return false }
            return line[start...].split(whereSeparator: \.isWhitespace).count <= promiseWords
        }
    }

    enum Wants { case work, calledOff, nothing }

    /// What the user's words want. `answering`: something waits on their
    /// answer (an approval, a question), so only an order for something else
    /// is new work.
    static func wants(_ text: String, answering: Bool = false) -> Wants {
        let said = sentences(text)
        let clauses = said.flatMap { $0.line.split(whereSeparator: { ",;".contains($0) }) }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if clauses.contains(where: { matches($0, calledOff) }) {
            return clauses.contains { matches($0, order) && !matches($0, calledOff) } ? .work : .calledOff
        }
        if answering {
            return clauses.contains { matches($0, order) && !matches($0, orderForIt) } ? .work : .nothing
        }
        // Beside a question about how things stand, only an order asks for
        // work ("Is it done? I can't see it.").
        if said.contains(where: { matches($0.line, statusQuestion) }) {
            return said.contains { matches($0.line, order) } || clauses.contains { matches($0, order) } ? .work : .nothing
        }
        return said.contains { !matches($0.line, pleasantry) } ? .work : .nothing
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static let determiners: Set<String> = ["the", "a", "an", "any", "your", "that", "this"]
    private static let notNames: Set<String> = ["i", "you", "we", "they", "it", "yet", "now", "with", "for", "to", "on", "in", "of", "and", "or", "but", "so", "because", "is", "was", "has", "have", "isn't", "wasn't", "hasn't", "haven't"]

    /// What a line names: up to three words after "the", "your" and the like.
    private static func named(_ text: String) -> Set<String> {
        let words = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) && $0 != "'" && $0 != "-" }.map(String.init)
        var found: Set<String> = []
        for (index, word) in words.enumerated() where determiners.contains(word) {
            found.formUnion(words[(index + 1)...].prefix(3).prefix { !notNames.contains($0) && !determiners.contains($0) })
        }
        return found
    }

    /// Whether `line` takes `claim` back, and doesn't only say something
    /// else isn't done ("I haven't added the chart yet."). In doubt it
    /// doesn't: nothing ran either way, so the note is still true.
    private static func takesBack(_ line: String, claim: String) -> Bool {
        guard matches(line, takenBack) else { return false }
        let denied = named(line)
        let claimed = named(claim)
        return denied.isEmpty || !denied.isDisjoint(with: claimed)
    }

    /// The reply leaves the user something to answer about the work.
    private static func asksBack(_ said: [(line: String, asks: Bool)]) -> Bool {
        guard let last = said.last else { return false }
        return last.asks && !matches(last.line, closingQuestion)
    }

    /// Each sentence, lowercased, without its end mark, and whether that was
    /// a question's.
    private static func sentences(_ text: String) -> [(line: String, asks: Bool)] {
        var found: [(line: String, asks: Bool)] = []
        var line = ""
        func close(asks: Bool) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { found.append((trimmed, asks)) }
            line = ""
        }
        for character in text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'") {
            if ".!?\n".contains(character) { close(asks: character == "?") } else { line.append(character) }
        }
        close(asks: false)
        return found
    }
}
