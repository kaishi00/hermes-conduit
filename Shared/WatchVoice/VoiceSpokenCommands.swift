//
//  VoiceSpokenCommands.swift
//  Conduit and the Conduit Watch app
//
//  The spoken commands a voice call answers itself, such as the end
//  phrases, shared so a Watch call ends on the same goodbye as a call on
//  the iPhone.
//

import Foundation

/// Shared canonicalization and whole-utterance matching for the spoken Voice
/// command phrase lists (Stop, End Conversation). The built-in lists follow
/// the app language (`VoiceSpokenCommandDefaults` in the iPhone app); the
/// Watch gets the resolved list with each call. Matching is deliberately
/// conservative: a command fires only when the ENTIRE transcribed utterance
/// equals an ENTIRE configured phrase after normalization — no substring,
/// fuzzy, or semantic matching. Both the transcript and the configured
/// phrases are normalized the same way, so stored phrases need not be
/// pre-trimmed or lowercased.
enum VoiceSpokenCommands {
    /// The built-in lists as they shipped before the built-ins followed the
    /// app language (Conduit reads those from its string catalog, one list
    /// per language). A stored list equal to one of these was never
    /// customized, so it goes back to following the app language.
    static let legacyStopPhrases = [
        "stop", "stop talking", "be quiet",
        "停止", "别说了", "不要说了",
    ]
    static let legacyEndConversationPhrases = [
        "goodbye", "bye", "end conversation", "that's all",
        "再见", "拜拜", "结束对话", "就这样吧",
    ]

    /// The first built-ins, English only. Development builds may have
    /// persisted these verbatim.
    static let previousDefaultStopPhrases = ["stop", "stop talking", "be quiet"]
    static let previousDefaultEndConversationPhrases = ["goodbye", "bye", "end conversation", "that's all"]

    /// True when a stored list is exactly one of `legacy` (compared in
    /// canonical form, order ignored): the user never customized it. A
    /// customized list, including one where the user deliberately removed
    /// a built-in or emptied it, is not.
    static func isUncustomized(_ stored: [String], legacy: [[String]]) -> Bool {
        let canonicalStored = Set(stored.map(canonicalized))
        guard !canonicalStored.isEmpty else { return false }
        return legacy.contains { Set($0.map(canonicalized)) == canonicalStored }
    }

    /// The list to persist after an edit: nil (follow the app language's
    /// built-ins) when the edit leaves exactly the built-ins, else the
    /// edited list.
    static func storedPhrases(_ phrases: [String], builtIns: [String]) -> [String]? {
        let canonical = canonicalizedPhraseList(phrases)
        return isUncustomized(canonical, legacy: [builtIns]) ? nil : canonical
    }

    /// The single normalization used on both utterances and configured
    /// phrases: case folding, typographic apostrophe folding (ASR emits
    /// U+2019 for the U+0027 in defaults like "that's all"), and
    /// leading/trailing whitespace and punctuation stripping (internal
    /// punctuation such as the folded apostrophe survives).
    static func canonicalized(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    /// True only when the whole utterance matches a whole configured phrase.
    /// An utterance that canonicalizes to empty never matches.
    static func matches(_ utterance: String, phrases: [String]) -> Bool {
        let normalized = canonicalized(utterance)
        guard !normalized.isEmpty else { return false }
        return phrases.contains { canonicalized($0) == normalized }
    }

    /// Spoken courtesies around an end phrase ("okay, goodbye", "bye,
    /// thanks"). Pairs are written as one entry, ahead of their single
    /// words so "for now" goes as a whole.
    private static let leadingCourtesies: [[String]] = [
        ["all", "right"], ["thank", "you"],
        ["ok"], ["okay"], ["alright"], ["thanks"], ["cool"], ["great"], ["well"], ["so"], ["please"], ["好的"], ["好"], ["谢谢"],
    ]
    private static let trailingCourtesies: [[String]] = [
        ["for", "now"], ["thank", "you"],
        ["thanks"], ["now"], ["then"], ["please"], ["谢谢"],
    ]

    /// Like `matches`, but for how a live model transcribes speech: inner
    /// spaces and punctuation don't count ("Good bye." is "goodbye"), up to
    /// three phrases may follow each other ("bye bye", "Bye. Goodbye."), and
    /// courtesies around them are allowed ("Okay, goodbye.", "Bye, thanks!").
    /// Anything else in the utterance still means it isn't a command
    /// ("goodbye to the old server" never matches).
    static func matchesSpokenCommand(_ utterance: String, phrases: [String]) -> Bool {
        if matches(utterance, phrases: phrases) { return true }
        var words = commandWords(utterance)
        stripCourtesies(&words)
        let spoken = words.joined()
        guard !spoken.isEmpty else { return false }
        let keys = Set(phrases.map { phrase -> String in
            var phraseWords = commandWords(phrase)
            stripCourtesies(&phraseWords)
            return phraseWords.joined()
        }.filter { !$0.isEmpty })
        return isSequence(Substring(spoken), of: keys, upTo: 3)
    }

    /// True when `text` is 1...`limit` of `keys` back to back.
    private static func isSequence(_ text: Substring, of keys: Set<String>, upTo limit: Int) -> Bool {
        guard limit > 0 else { return false }
        return keys.contains { key in
            guard text.hasPrefix(key) else { return false }
            let rest = text.dropFirst(key.count)
            return rest.isEmpty || isSequence(rest, of: keys, upTo: limit - 1)
        }
    }

    /// Asking a live call to hang up (English). These end a live call
    /// (GPT-Live, Gemini, Grok) alongside the user's end phrases, even when
    /// the model doesn't close it itself.
    static let hangUpPhrases = [
        "hang up", "end the call", "end this call", "end call",
        "end the conversation", "end this conversation", "close the call",
        "you can hang up", "go ahead and hang up",
    ]

    /// True when a live call's user turn, all of it, asks to end the call:
    /// one of their end phrases, or asking to hang up. An emptied end list
    /// turns ending by voice off, hang-up requests included.
    static func asksToEndCall(_ utterance: String, endPhrases: [String]) -> Bool {
        guard !endPhrases.isEmpty else { return false }
        return matchesSpokenCommand(utterance, phrases: endPhrases + hangUpPhrases)
    }

    /// "Hang", "End the": the start of asking to hang up, before the rest
    /// is written. Not "you can" or "go ahead": they answer things too.
    static func startsAHangUp(_ utterance: String, endPhrases: [String]) -> Bool {
        guard !endPhrases.isEmpty else { return false }
        var words = commandWords(utterance)
        while words.count > 1, leadingCourtesies.contains([words[0]]) { words.removeFirst() }
        guard let first = words.first, ["hang", "end", "close"].contains(first) else { return false }
        return hangUpPhrases.contains { phrase in
            let whole = phrase.split(separator: " ").map(String.init)
            return words.count < whole.count && Array(whole.prefix(words.count)) == words
        }
    }

    /// "Bye" counts whatever their list holds: a model goes by it too.
    private static let alwaysGoodbye = ["goodbye", "bye"]

    /// Whether words say goodbye, also inside a longer sentence ("Okay,
    /// goodbye then, talk to you soon."). Asking to hang up has to be all
    /// they say: "Goodbye. Wait, don't hang up" is no goodbye.
    static func saysGoodbye(_ words: String, endPhrases: [String]) -> Bool {
        if asksToEndCall(words, endPhrases: endPhrases) { return true }
        let said = commandWords(words).joined(separator: " ")
        guard !hangUpPhrases.contains(where: { " \(said) ".contains(" \($0) ") }),
              !asksToStay(words, endPhrases: endPhrases) else { return false }
        return hasGoodbye(said, endPhrases: endPhrases)
    }

    /// "Wait, don't hang up", "Don't say goodbye yet": they ask for the call
    /// to go on (English), and say no goodbye after it.
    static func asksToStay(_ words: String, endPhrases: [String]) -> Bool {
        let clauses = words.components(separatedBy: CharacterSet(charactersIn: ".!?,;:\u{2026}\u{2014}\u{3002}\u{FF01}\u{FF1F}\u{FF0C}\u{3001}"))
        for clause in clauses.reversed() {
            let said = commandWords(clause).joined(separator: " ")
            if said.range(of: stayPattern, options: .regularExpression) != nil { return true }
            if asksToEndCall(clause, endPhrases: endPhrases) || hasGoodbye(said, endPhrases: endPhrases) { return false }
        }
        return false
    }

    /// One clause of it: "No wait", "Hold on a second", "Please don't hang up yet".
    private static let stayPattern: String = "^(?:(?:no|oh|okay|ok|please|actually) )*(?:wait|hold on|hang on)(?: (?:just )?(?:(?:a|one) (?:second|sec|moment|minute|bit|while)|one more thing))?$"
        + "|\\b(?:don't|dont|do not|not|never) (?:(?:say|saying) (?:goodbye|bye)|(?:" + hangUpPhrases.joined(separator: "|") + "))\\b"

    /// A goodbye anywhere in `said`, words parted by one space.
    private static func hasGoodbye(_ said: String, endPhrases: [String]) -> Bool {
        (endPhrases + alwaysGoodbye).contains { phrase in
            let key = commandWords(phrase).joined(separator: " ")
            guard !key.isEmpty else { return false }
            // Chinese and Japanese are written without spaces.
            let unspaced = key.range(of: #"[\p{Han}\p{Hiragana}\p{Katakana}]"#, options: .regularExpression) != nil
            return unspaced ? said.contains(key) : " \(said) ".contains(" \(key) ")
        }
    }

    /// Whether words still being written say goodbye, or may go on to: "Good",
    /// "Okay,", "Hang".
    static func mayBeGoodbye(_ open: String, endPhrases: [String]) -> Bool {
        if saysGoodbye(open, endPhrases: endPhrases) || startsAHangUp(open, endPhrases: endPhrases) { return true }
        var words = commandWords(open)
        stripCourtesies(&words)
        guard !words.isEmpty else { return true }
        let said = words.joined()
        return leadingCourtesies.contains { $0.joined().hasPrefix(said) } || (endPhrases + alwaysGoodbye).contains { commandWords($0).joined().hasPrefix(said) }
    }

    /// Whether words handed over before their turn ended may still turn
    /// into a hang-up, or out of one ("Hang up… the laundry").
    static func mayGoOnToHangUp(_ open: String, endPhrases: [String]) -> Bool {
        !endsASentence(open) && (asksToEndCall(open, endPhrases: endPhrases) || startsAHangUp(open, endPhrases: endPhrases))
    }

    /// Whether the last words of a turn already handed over end the call: a
    /// goodbye of its own, after a finished sentence or begun as a new one
    /// ("Check the weather" … "Goodbye."), else what they make of the words
    /// before them ("Please don't" … "hang up.").
    static func tailEndsCall(_ tail: String, after before: String, endPhrases: [String]) -> Bool {
        let own = endsASentence(before) || tail.first(where: \.isLetter)?.isUppercase == true
        return asksToEndCall(own ? tail : before + " " + tail, endPhrases: endPhrases)
    }

    private static func endsASentence(_ text: String) -> Bool {
        text.last { !$0.isWhitespace }.map { ".!?\u{3002}\u{FF01}\u{FF1F}\u{061F}\u{2026}".contains($0) } ?? true
    }

    /// "End call:" at the very start of a GPT-Live delegation: the model,
    /// having said its goodbye, asks Conduit to close the call (GPT-Live
    /// has no function tools, so this stands in for end_conversation).
    /// "End the call:" counts too, should the model paraphrase it.
    static func isEndCallMarker(_ request: String) -> Bool {
        request.range(of: #"^\s*end[ -]?(?:(?:the|this)\s+)?call\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func commandWords(_ text: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .subtracting(CharacterSet(charactersIn: "'"))
        return canonicalized(text)
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    private static func stripCourtesies(_ words: inout [String]) {
        var changed = true
        while changed {
            changed = false
            for courtesy in leadingCourtesies where words.count > courtesy.count && Array(words.prefix(courtesy.count)) == courtesy {
                words.removeFirst(courtesy.count)
                changed = true
            }
            for courtesy in trailingCourtesies where words.count > courtesy.count && Array(words.suffix(courtesy.count)) == courtesy {
                words.removeLast(courtesy.count)
                changed = true
            }
        }
    }

    /// Save-time canonicalization for a phrase list: trim each entry, drop
    /// entries that canonicalize to empty, and de-duplicate by the same
    /// canonical form used at runtime — keeping the first occurrence's
    /// trimmed display form so user capitalization survives.
    static func canonicalizedPhraseList(_ phrases: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for phrase in phrases {
            let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            let canonical = canonicalized(trimmed)
            guard !canonical.isEmpty, seen.insert(canonical).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}

/// The words a handoff took on a call whose handoffs close the user's turn
/// (the GA events): ones begun soon after finish them, also when the model
/// spoke in between ("Please don't" … "Sure." … "hang up."), since
/// transcription runs behind the audio. The iPhone and the Watch share it.
struct LiveHandedOverWords {
    static let window: TimeInterval = 5
    private var last: (text: String, at: TimeInterval)?
    private var before: String?
    private var begun = false

    mutating func took(_ text: String, at time: TimeInterval) {
        last = (text, time)
    }

    /// The user speaks: only a turn's first words say what it follows.
    mutating func heard(at time: TimeInterval) {
        guard !begun else { return }
        begun = true
        before = last.flatMap { time - $0.at <= Self.window ? $0.text : nil }
        last = nil
    }

    /// Their turn is over: the words it finishes, or nil for one of its own.
    mutating func finish(at time: TimeInterval) -> String? {
        heard(at: time)
        defer {
            before = nil
            begun = false
        }
        return before
    }
}

/// They asked for something in a drop of the connection and then said
/// goodbye, in a later drop or out loud once it was back: the call ends once
/// the model is done with the request. Its first finished turn may only be
/// "Sure.", said before it hands the request over, so the call waits for
/// quiet, and for the answer to what was handed over, but never long: Hermes'
/// later answer is in the chat. Every live call on the iPhone uses it; the
/// desktop's is LeaveTaking (endCall.ts).
struct LiveLeaveTaking {
    static let quiet: TimeInterval = 3
    static let answer: TimeInterval = 15
    static let tail: TimeInterval = 2
    private var dueAt: TimeInterval?
    /// When the call would have ended, had they not begun to talk again: a
    /// goodbye said twice doesn't start the wait over.
    private var takenBackDue: TimeInterval?
    private var paused = false
    private var modelEndedAt: TimeInterval?
    /// What they said since, and the word it may have cut in two.
    private var late = ""
    private var begun = ""
    /// The handoffs whose answer is still to come: one answered, or
    /// cancelled, says nothing of the others.
    private var owed: Set<String> = []
    /// The newest drop, counted from 1, and those whose words are still being
    /// written: the model has none of them yet.
    private(set) var drops = 0
    private var writing: Set<Int> = []
    /// The model was given what they asked for in a drop, or is about to be.
    private var asked = false
    /// When it last finished a turn since, and whether another drop cut it off
    /// before it had been quiet for long enough.
    private var finishedAt: TimeInterval?
    private var cutOff = false
    /// The goodbye came after everything said up to this drop.
    private var goodbyeAfter = 0

    var isLeaving: Bool { dueAt != nil }
    var isWriting: Bool { !writing.isEmpty }

    /// What they said in a drop is being written, for the model to get.
    mutating func written() -> Int {
        drops += 1
        writing.insert(drops)
        return drops
    }

    /// The words of that drop are here, or never will be.
    mutating func came(_ drop: Int) { writing.remove(drop) }

    /// The model is given what they asked for in a drop.
    mutating func asks(at time: TimeInterval) {
        settle(at: time)
        // What was handed over for an earlier drop's request is still owed;
        // other work never holds the call.
        if !asked { owed = [] }
        asked = true
        finishedAt = nil
        cutOff = false
        wait(Self.answer, from: time)
    }

    /// Something they asked for in a drop is still to reach the model, or it
    /// isn't done with it.
    func isUnsettled(at time: TimeInterval) -> Bool {
        isWriting || asked && (cutOff || (finishedAt.map { time - $0 <= stillness } ?? true))
    }

    /// How long the model has to be quiet to be done with the request: longer
    /// while something it handed over for it has no answer.
    private var stillness: TimeInterval { owed.isEmpty ? Self.quiet : Self.answer }

    /// Whether they said goodbye after all they said in `drop`, so its words
    /// don't take it back.
    func stands(over drop: Int) -> Bool { isLeaving && goodbyeAfter >= drop }

    /// They said goodbye in `drop`, or out loud since the last one.
    mutating func start(at time: TimeInterval, after drop: Int? = nil) {
        paused = false
        // Never past what they said since: only a later goodbye covers that.
        goodbyeAfter = max(isLeaving ? goodbyeAfter : 0, drop ?? drops)
        dueAt = time + Self.answer
        let before = takenBackDue
        hurry(at: time)
        if let before, let dueAt { self.dueAt = min(before, dueAt) }
        takenBackDue = nil
    }

    /// Nothing asked is left for the model to start on: only quiet is waited for.
    mutating func hurry(at time: TimeInterval) {
        if !isWriting, owed.isEmpty, !asked || finishedAt != nil { wait(Self.quiet, from: time) }
    }

    /// They said something else, or the call is ending already.
    mutating func cancel() {
        if let dueAt { takenBackDue = paused ? nil : dueAt }
        dueAt = nil
        paused = false
        modelEndedAt = nil
    }

    /// The model closed the call itself, and the call stays. `open` is what
    /// they're saying so far: a word cut in two ("Goodb" … "ye") is read whole.
    mutating func modelEnds(at time: TimeInterval, open: String = "") {
        modelEndedAt = time
        late = ""
        begun = String(open.reversed().prefix(while: \.isLetter).reversed())
    }

    /// Whether a piece of what they're saying takes the goodbye back. Right
    /// after the model closed the call it may be the goodbye it heard,
    /// written late; anything else ("Wait, don't hang up") keeps the call.
    mutating func takesBack(_ piece: String, at time: TimeInterval, endPhrases: [String]) -> Bool {
        guard isTail(at: time) else { return true }
        if late.isEmpty, piece.first?.isLetter == true { late = begun }
        late += piece
        return !VoiceSpokenCommands.mayBeGoodbye(late, endPhrases: endPhrases)
    }

    /// The same once their turn is written out. One whose words were all
    /// there before the model closed the call is what it closed it on, and so
    /// is one that came whole, with no pieces, unless it asks to stay.
    /// The next turn is read by itself.
    mutating func takesBack(finished turn: String, at time: TimeInterval, endPhrases: [String]) -> Bool {
        guard isTail(at: time) else { return true }
        defer { (late, begun) = ("", "") }
        if VoiceSpokenCommands.asksToStay(turn, endPhrases: endPhrases) { return true }
        return !late.isEmpty && ![late, turn].contains { VoiceSpokenCommands.saysGoodbye($0, endPhrases: endPhrases) }
    }

    private func isTail(at time: TimeInterval) -> Bool {
        modelEndedAt.map { time - $0 <= Self.tail } ?? false
    }

    /// What they went on to say was no goodbye said again: the next one
    /// starts the wait over.
    mutating func wentOn() { takenBackDue = nil }

    /// The connection dropped again: they may say something else meanwhile.
    mutating func pause(at time: TimeInterval) {
        paused = isLeaving
        takenBackDue = nil
        settle(at: time)
        cutOff = asked
    }

    /// It's back, and they said nothing: the goodbye stands.
    mutating func resume(at time: TimeInterval) {
        guard paused else { return }
        paused = false
        wait(Self.answer, from: time)
    }

    mutating func modelSpeaks(at time: TimeInterval) {
        // Going on before it was quiet for long: that turn wasn't its last
        // about the request.
        settle(at: time)
        finishedAt = nil
        wait(Self.answer, from: time)
    }

    /// The model handed work over: what it says before the answer doesn't
    /// end the call.
    mutating func handedOver(_ id: String, at time: TimeInterval) {
        owed.insert(id)
        wait(Self.answer, from: time)
    }

    /// The model was given that one's answer.
    mutating func told(_ id: String, at time: TimeInterval) {
        settle(at: time)
        // Other work's answer changes nothing.
        guard owed.remove(id) != nil else { return }
        // It has yet to say that answer.
        if asked, finishedAt != nil { finishedAt = time }
        wait(Self.answer, from: time)
    }

    mutating func modelFinished(at time: TimeInterval) {
        settle(at: time)
        if asked {
            finishedAt = time
            cutOff = false
        }
        wait(owed.isEmpty && !isWriting ? Self.quiet : Self.answer, from: time)
    }

    /// `holding`: their request is still being put right (it hasn't gone out,
    /// or the model spoke of work it never handed over), which gets a while
    /// longer.
    func isDue(at time: TimeInterval, holding: Bool = false) -> Bool {
        guard let dueAt, !paused, !isWriting else { return false }
        return time >= dueAt + (holding ? Self.answer : 0)
    }

    private mutating func settle(at time: TimeInterval) {
        guard asked, !cutOff, let finishedAt, time - finishedAt > stillness else { return }
        asked = false
    }

    private mutating func wait(_ interval: TimeInterval, from time: TimeInterval) {
        if isLeaving { dueAt = time + interval } else { takenBackDue = nil }
    }
}

/// GPT-Live can hand over before the user's last words are written, and
/// "Hang up" may go on ("… the laundry"): handoffs made on words that would
/// end the call as they stand, or start to, wait for the turn's final, or
/// for `wait` when none comes. The iPhone's and the Watch's calls share it.
struct LiveHeldHandoffs {
    static let wait: TimeInterval = 3
    private(set) var items: [(id: String, text: String)] = []
    private(set) var since: TimeInterval?

    var isEmpty: Bool { items.isEmpty }

    /// Keeps the handoff, and returns true, when `open` (the user's turn as
    /// heard so far) has to finish first. Another handoff in the same turn
    /// joins the wait, never extends it, also one that carries no text.
    mutating func hold(id: String, text: String, open: String, endPhrases: [String], at time: TimeInterval) -> Bool {
        guard !open.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !VoiceSpokenCommands.isEndCallMarker(text),
              !items.isEmpty
                || !text.isEmpty && (VoiceSpokenCommands.asksToEndCall(open, endPhrases: endPhrases)
                    || VoiceSpokenCommands.startsAHangUp(open, endPhrases: endPhrases)
                    || VoiceSpokenCommands.asksToEndCall(text, endPhrases: endPhrases)) else { return false }
        items.append((id, text))
        since = since ?? time
        return true
    }

    func isDue(at time: TimeInterval) -> Bool { since.map { time - $0 >= Self.wait } ?? false }

    mutating func take() -> [(id: String, text: String)] {
        defer { self = Self() }
        return items
    }
}
