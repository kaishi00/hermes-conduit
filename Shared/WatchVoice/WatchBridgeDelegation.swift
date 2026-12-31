//
//  WatchBridgeDelegation.swift
//  Conduit and the Conduit Watch app
//
//  GPT-Live's delegations in a Watch call (designs/apple-watch-gpt-live.md).
//  GPT-Live has no tools of its own on the subscription: it hands real
//  work to the app, and on the phone each delegation runs as a Hermes
//  background job (GPTLiveDelegationBridge). The Watch does the same
//  through the call's grant: start_job sealed through the push relay, the
//  job's news asked for the same way, and its outcome sent back on the
//  delegation. The texts mirror the phone's, checked by parity tests.
//  Written for the model, not shown, so not localized.
//

import Foundation

/// One spendable generation per user turn. Frameless speech may span
/// several rows. GA closes on delegation before trailing deltas arrive:
/// match desktop's two-second tail window until the model speaks.
struct LiveDelegationAdmission {
    private var seen: Set<String> = []
    private var open = false
    static let noNewInput = "No new user input. Do not repeat a previous request or claim a new send."
    static let waitingForInput = "No new request sent yet. Wait for the final words. If no send is confirmed, ask the user to repeat; do not retry yourself."
    static let tailWindow: TimeInterval = 2
    private var tailUntil: TimeInterval?
    private var gaTail = false
    private(set) var generation = 0
    private var spent: Int?
    private(set) var speechAt: TimeInterval?
    private var early: (id: String, expected: String?, job: Job?, bound: Bool, until: TimeInterval)?
    private var chat: (count: Int, until: TimeInterval)?
    /// The found chats while the user speaks over them.
    private var heldChat: (count: Int, until: TimeInterval)?

    /// The job a "Job 2:" or "Add to job 2:" names.
    private struct Job {
        let number: Int
        let addition: Bool

        init?(_ text: String) {
            if let marker = WatchBridgeDelegation.addToJobMarker(in: text) {
                number = marker.number
                addition = true
            } else if let marker = WatchBridgeDelegation.jobMarker(in: text) {
                number = marker.number
                addition = false
            } else {
                return nil
            }
        }

        /// The user's words for it, when they change or add to it.
        func delegation(_ words: String) -> String? {
            guard WatchBridgeDelegation.directedChange(words, number: number, addition: true)
                || (!addition && WatchBridgeDelegation.directedChange(words, number: number)) else { return nil }
            return "\(addition ? "Add to job" : "Job") \(number): \(words.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }

    static func namesJob(_ text: String) -> Bool { Job(text) != nil }

    private mutating func holdChat() {
        if let chat { heldChat = chat }
        chat = nil
    }

    /// The user's turn is over. An "okay" over the found chats leaves them
    /// to be read (issue 5128); anything else they said is about something new.
    /// The phone's only: on the Watch the "okay" is a fresh turn, which
    /// `take` spends on the read.
    mutating func userFinished(acknowledging: Bool) {
        if acknowledging, chat == nil { chat = heldChat }
        heldChat = nil
    }

    mutating func speechStarted(at time: TimeInterval) {
        // Only an unbound exact echo may cross into its first spoken turn.
        if early?.bound == true { early = nil } else { early?.bound = true }
        holdChat()
        if gaTail { open = false }
        gaTail = false
        tailUntil = nil
        speechAt = time
    }

    /// A clock alone cannot tie a textless call to a future speaker. Require
    /// an already-started input turn, or an exact echo of the next final.
    /// Retry as plain user words, never replay a model's command/permission.
    /// A job marker on speech already started keeps only which job it named:
    /// the user's own words must direct the change (issue 5128).
    mutating func waitForWords(id: String, text: String, at time: TimeInterval) -> Bool {
        let plain = WatchBridgeDelegation.removingQuickMarker(text)
        let checked = plain.replacingOccurrences(of: #"\d:\d"#, with: "", options: .regularExpression)
        guard !open, early.map({ $0.until < time }) ?? true else { return false }
        let echo = Self.echo(plain)
        // Punctuation alone is not a command. Require an exact echo for colon text.
        let bound = speechAt.map { (0...5).contains(time - $0) } == true
        let job = Job(plain)
        guard job == nil || bound else { return false }
        let started = job != nil || bound && !checked.contains(":") && !checked.contains("：")
        guard started || !echo.isEmpty else { return false }
        early = (id, started ? nil : echo, job, bound, time + 5)
        return true
    }

    private static func echo(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?"))
    }

    /// The early delegation these final words are for, and the text to
    /// delegate it with: none, or the job it named and these words.
    mutating func retry(for words: String, at time: TimeInterval) -> (id: String, text: String)? {
        defer { early = nil; speechAt = nil }
        guard let early, time <= early.until, generation != spent, !Self.echo(words).isEmpty,
              early.expected == nil || early.expected == Self.echo(words) else { return nil }
        guard let job = early.job else { return (early.id, "") }
        return job.delegation(words).map { (early.id, $0) }
    }

    mutating func foundChats(_ count: Int, for turn: Int, at time: TimeInterval) {
        guard generation == turn, spent == turn, speechAt == nil, count > 0 else { return }
        chat = (count, time + 30)
    }

    mutating func takeChat(_ text: String, at time: TimeInterval) -> Bool {
        guard let chat, time <= chat.until,
              let raw = VoiceChatToolText.readChatMarker(in: text) ?? VoiceChatToolText.openChatMarker(in: text),
              let number = Int(raw), number > 0, number <= chat.count else { return false }
        self.chat = nil
        return true
    }

    mutating func receive(_ id: String) -> Bool { seen.insert(id).inserted }

    /// True for a fragment already covered by a delegation.
    mutating func input(at time: TimeInterval) -> Bool {
        if !open {
            open = true
            gaTail = tailUntil.map { time <= $0 } == true
            if !gaTail {
                generation += 1
                holdChat()
            }
            tailUntil = nil
        }
        return generation == spent
    }

    mutating func finish() { open = false }
    mutating func modelSpoke() {
        if gaTail { open = false }
        tailUntil = nil
    }
    mutating func reconnect() {
        early = nil
        speechAt = nil
        chat = nil
        heldChat = nil
        open = false
        tailUntil = nil
    }

    /// Reserve synchronously. A phone call can start with a single
    /// provider request before speech (#4096).
    mutating func take(at time: TimeInterval, ga: Bool, opening: Bool = false) -> Bool {
        guard generation != spent, generation > 0 || opening else { return false }
        early = nil
        speechAt = nil
        chat = nil
        heldChat = nil
        spent = generation
        if ga { tailUntil = time + Self.tailWindow }
        return true
    }
}

enum WatchBridgeDelegation {
    /// The user's own instruction, not a job number invented by the model,
    /// must direct a change. Don't match quoted examples inside a sentence.
    static func directedChange(_ said: String, number: Int? = nil, addition: Bool = false) -> Bool {
        let words = said.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: #"[.!?]+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[,\s]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"^(?:hermes |please )+"#, with: "", options: .regularExpression)
        if let range = words.range(of: #"^(?:(?:for|add to|change|stop|pause|cancel|update) )?job #?([0-9]+)\b"#, options: .regularExpression) {
            guard let number else { return false }
            guard Int(String(words[range].filter(\.isNumber))) == number else { return false }
            // Naming a job in a status question isn't a change.
            let action = addition ? #"^add to job "# : #"^(?:change|stop|pause|cancel|update) job "#
            if words.range(of: action, options: .regularExpression) != nil { return true }
            let rest = String(words[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " :"))
            return directedChange(rest, addition: addition)
        }
        let pattern = addition
            ? #"^(?:also (?:ask|include|check|add|tell|find)|add|include) .+|^and (?!.*\b(?:cancel|stop|pause|hold|change|redirect|never mind|instead|make it|don[’\x27]t|not)\b).+ too$"#
            : #"^(?:(?:(?:no wait|wait|actually) )?(?:(?:cancel|stop|pause|hold) (?:that|it|the job|that job)(?: for a minute)?|never mind)(?: please)?|(?:annule|arrête|suspends) (?:ça|la tâche|cette tâche)|(?:(?:no wait|wait|actually) )?(?:make it|change (?:it|that) to|use .+ instead)\b.*)$"#
        return words.range(of: pattern, options: .regularExpression) != nil
    }
    static let changeNotSent = "No change sent. Ask which job the user wants to change."

    /// Preserve commands but do not let an ordinary summary substitute
    /// one subquestion for a multipart request. Context is added later.
    static func groundedItem(_ itemText: String, userWords: String) -> String {
        let own = itemText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userWords.isEmpty, !own.isEmpty else { return own }
        if newJobMarker(in: own) != nil { return "New job: " + userWords }
        let body = removingQuickMarker(own)
        if VoiceSpokenCommands.isEndCallMarker(body) || VoiceChatToolText.findChatMarker(in: body) != nil
            || VoiceChatToolText.readChatMarker(in: body) != nil || VoiceChatToolText.openChatMarker(in: body) != nil
            || jobMarker(in: body) != nil || addToJobMarker(in: body) != nil { return own }
        return body == own ? userWords : "Quick: " + userWords
    }

    /// GPTLiveConversationController.delegationContextMarker.
    static let contextMarker = "\n\n[Recent voice conversation, for context only. Do just the request above: earlier requests marked \"handled separately\" were passed on before (to a job, the chat, or an answer, or turned down), so skip them unless the request above asks for them.]\n"
    /// The host takes up to 3,000 bytes of instructions for a Watch job
    /// (WATCH_JOB_MAX_INSTRUCTION_BYTES); JSON escaping needs some room.
    static let maxRequestBytes = 2_600
    /// The lines of conversation a request carries for context, at most.
    static let contextLines = 8
    /// Less room than this isn't worth the start of a longer line.
    static let minimumClippedLine = 200

    /// The relay or Hermes turned away a call that went out because its
    /// grant is over, so it didn't run: `WatchToolRelayClient`'s reasons
    /// for those answers, pinned by a test against the client.
    /// The call's grant ran out, for a relay call that failed: one that may
    /// have gone out counts only when the relay or Hermes turned it away.
    static func grantRanOut(reason: String, grantGone: Bool, sent: Bool) -> Bool {
        sent ? refused(reason) : grantGone || reason == "grantExpiring"
    }

    /// VoiceThreadRouting.removingQuickMarker for the marked form the models
    /// write ("Quick: …", "quickly, …"): routing, not part of the task.
    static func removingQuickMarker(_ request: String) -> String {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let marker = trimmed.range(of: #"^(quickly|quick)\s*[:,，：]\s*|^(快速|快)\s*[:,，：]\s*"#,
                                         options: [.regularExpression, .caseInsensitive]) else { return trimmed }
        let rest = trimmed[marker.upperBound...]
        return rest.isEmpty ? trimmed : String(rest)
    }

    /// GPTLiveDelegationBridge.statusContext for the Watch's relay jobs:
    /// each running job by its number, as the phone tells GPT-Live.
    static func statusContext(_ jobs: [(number: Int, title: String, status: String)]) -> String {
        guard !jobs.isEmpty else { return "[Background jobs: none running.]" }
        let lines = jobs.map { "Job \($0.number) (\($0.title)): \(statusName($0.status))" }
        return "[Background jobs: " + lines.joined(separator: "; ") + ".]"
    }

    /// The host's job status, in GeminiLiveToolBridge.statusName's words.
    static func statusName(_ status: String) -> String {
        status == "needs_approval" ? "needs_approval_on_the_watch" : status
    }

    /// `grantRanOut` without its closing period, to sit inside a sentence.
    static var grantRanOutClause: String {
        grantRanOut.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    static func refused(_ reason: String) -> Bool {
        ["relay 401", "relay 404", "relay 410", "host 403", "host 410"].contains(reason)
            || reason.hasSuffix(" grant_exhausted")
    }

    struct Line: Equatable {
        var role: WatchVoiceWire.DirectTurn.Role
        var text: String
        /// Already passed on with an earlier delegation.
        var handled: Bool
        /// The user's, and Hermes never got it: Conduit answered that
        /// delegation itself, or its request was refused.
        var kept = false
        /// A request Hermes took brought it already.
        var heard = true

        var spoken: String {
            let speaker = role == .user ? (handled ? "User (handled separately): " : "User: ") : "Assistant: "
            return speaker + text + "\n"
        }
    }

    /// The words a delegation asks for, on the phone and the Watch alike:
    /// its own text when that adds something, otherwise the user's words
    /// since the last delegation. Codex's ChatGPT-plan delegations have
    /// carried the newest transcript line as their text since about
    /// 2026-11-11, so a request split by pauses would reach Hermes as its
    /// last piece alone (issue 2292): text found word for word in what the
    /// user said gives way to all of it. A routing marker the model put
    /// first ("Quick:", "Job 2:", "New job:") stays in front; any other
    /// command ("Read chat: 2") keeps its own words. Not UI copy.
    static func requestWords(itemText: String, userWords: String) -> String {
        let own = itemText.trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = userWords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !own.isEmpty else { return spoken }
        guard !spoken.isEmpty else { return own }
        // "Read chat 2" and "Open chat: 2" name a chat by its number alone,
        // with or without a colon.
        guard VoiceChatToolText.readChatMarker(in: own) == nil,
              VoiceChatToolText.openChatMarker(in: own) == nil else { return own }
        let said = " " + comparable(spoken) + " "
        func repeats(_ text: Substring) -> Bool {
            let words = comparable(String(text))
            return !words.isEmpty && said.contains(" " + words + " ")
        }
        // "Quick:" or "quickly," first, then the rest read as below.
        let quick = removingQuickMarker(own)
        let hasQuick = quick != own && own.hasSuffix(quick)
        let body = hasQuick ? quick : own
        var markers = hasQuick ? [own.dropLast(quick.count).trimmingCharacters(in: .whitespaces)] : []
        // Before a colon: a job marker leads a request of the user's; any
        // other ("Read chat: 2", "Approve:", "End call:") is a command whose
        // words are its own, so the text stays as the model wrote it.
        // A colon between digits is a time ("9:30"), not a marker;
        // "Answer:2" is still one.
        if let colon = body.indices.first(where: { index in
               (body[index] == ":" || body[index] == "：")
                   && !(index > body.startIndex && body[body.index(before: index)].isNumber
                        && body[body.index(after: index)...].first?.isNumber == true)
           }),
           body[..<colon].split(separator: " ").count <= maxMarkerWords {
            guard isJobMarker(body[..<colon]) else { return own }
            markers.append(String(body[...colon]))
            let rest = body[body.index(after: colon)...]
            return repeats(rest) ? (markers + [spoken]).joined(separator: " ") : own
        }
        return repeats(body[...]) ? (markers + [spoken]).joined(separator: " ") : own
    }

    /// "New job", "Job 2" or "Add to job 2": the markers whose words after
    /// the colon are the user's request (GPTLiveDelegationBridge).
    static func isJobMarker(_ marker: Substring) -> Bool {
        marker.trimmingCharacters(in: .whitespaces)
            .range(of: #"^(new job|job \d+|add to job \d+)$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A marker before a delegation's colon is a few words at most
    /// ("Call me about job 2").
    static let maxMarkerWords = 5

    /// `text` as words to compare: lowercased, letters and digits only,
    /// one space between words.
    static func comparable(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// The work a delegation asks for: its words (requestWords), with the
    /// recent conversation for context, as the phone builds it
    /// (GPTLiveConversationController.delegationRequest), within the host's
    /// limit. Empty when there's nothing to ask for.
    static func request(itemText: String, lines: [Line]) -> String {
        requestWithKept(itemText: itemText, lines: lines).request
    }

    /// The request, and which of the kept `lines` and of those no request
    /// brought before it carries.
    static func requestWithKept(itemText: String, lines: [Line]) -> (request: String, kept: [Int], fresh: [Int]) {
        let userWords = lines.filter { $0.role == .user && !$0.handled }.map(\.text).joined(separator: " ")
        let request = clipped(requestWords(itemText: itemText, userWords: userWords), bytes: maxRequestBytes)
        guard !request.isEmpty else { return ("", [], []) }
        var room = maxRequestBytes - request.utf8.count - contextMarker.utf8.count
        // The lines Hermes never got come first, however far back: they are
        // what a retry is about. Then, while they fit, the newest ones and
        // the rest since the last request Hermes took (Eric, 2026-12-30).
        var context: [Int: String] = [:]
        for index in lines.indices.reversed() where lines[index].kept {
            let text = lines[index].spoken
            if text.utf8.count <= room {
                context[index] = text
                room -= text.utf8.count
            } else if context.isEmpty, room > minimumClippedLine {
                // One long line alone: its start rather than nothing.
                context[index] = clipped(text, bytes: room - 1) + "\n"
                room = 0
            }
        }
        let newest = lines.count - contextLines
        for index in lines.indices.reversed() where !lines[index].kept && (index >= newest || !lines[index].heard) {
            let text = lines[index].spoken
            guard text.utf8.count <= room else { break }
            context[index] = text
            room -= text.utf8.count
        }
        guard !context.isEmpty else { return (request, [], []) }
        return (request + contextMarker + context.sorted { $0.key < $1.key }.map(\.value).joined(),
                context.keys.filter { lines[$0].kept }, context.keys.filter { !lines[$0].heard })
    }

    /// `text` cut to `bytes` UTF-8 bytes, never inside a character.
    static func clipped(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var result = ""
        var size = 0
        for character in text {
            let width = String(character).utf8.count
            guard size + width <= bytes else { break }
            result.append(character)
            size += width
        }
        return result
    }

    /// GPTLiveDelegationBridge's quiet note once Hermes took the job; with
    /// the job's number in this call when it can take corrections.
    static func working(title: String, number: Int? = nil) -> String {
        guard let number else {
            return "This is being worked on as a background job (\"\(title)\"). Its result will follow on this delegation; don't guess it."
        }
        return "This is being worked on as background job \(number) (\"\(title)\"). Its result will follow on this delegation; don't guess it. If the user corrects or changes it while it runs, delegate their words starting with \"Job \(number):\"."
    }

    // MARK: Follow-ups (#455)

    /// GPTLiveDelegationBridge.jobMarker: "Job 2: make it Alex" → (2,
    /// "make it Alex"), only at the very start, never a time or a decimal.
    static func jobMarker(in request: String) -> (number: Int, rest: String)? {
        guard let range = request.range(of: #"^\s*job\s*#?\s*[0-9]{1,4}\s*[:,.\-–—](?![0-9])"#, options: [.regularExpression, .caseInsensitive]),
              let number = Int(String(request[range].filter { $0.isASCII && $0.isNumber })) else { return nil }
        let rest = request[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (number, rest)
    }

    /// GPTLiveDelegationBridge.addToJobMarker: "Add to job 2: a quiet
    /// table" → (2, "a quiet table"), an addition that steers the job.
    static func addToJobMarker(in request: String) -> (number: Int, rest: String)? {
        guard let range = request.range(of: #"^\s*add\s+to\s+job\s*#?\s*[0-9]{1,4}\s*[:,.\-–—](?![0-9])"#, options: [.regularExpression, .caseInsensitive]),
              let number = Int(String(request[range].filter { $0.isASCII && $0.isNumber })) else { return nil }
        let rest = request[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (number, rest)
    }

    /// GPTLiveDelegationBridge.newJobMarker: "New job: check the weather"
    /// → "check the weather": separate work, never the answer to the
    /// question a call from Hermes waits on.
    static func newJobMarker(in request: String) -> String? {
        guard let range = request.range(of: #"^\s*new\s+job\s*[:,.\-–—]"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return request[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// GPTLiveDelegationBridge.followUpWords: the user's own words since
    /// the last delegation, else the delegation's.
    static func followUpWords(userWords: String, delegated: String) -> String {
        let spoken = userWords.trimmingCharacters(in: .whitespacesAndNewlines)
        guard spoken.isEmpty else { return spoken }
        let own = delegated.components(separatedBy: contextMarker).first ?? delegated
        return own.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// GPTLiveDelegationBridge.followUpReply: taken, quiet, since the model
    /// already acknowledged it; not taken, said aloud.
    static func followUpReply(_ outcome: WatchJobAnswer.FollowUp) -> (text: String, speakable: Bool) {
        switch outcome {
        case .interrupted(let title):
            return ("Conduit put the user's words into \(WatchJobAnswer.quoted(title)) at once; the job keeps its work so far and changes course now. Its result still follows on the earlier delegation; don't guess it.", false)
        case .queued(let title):
            return ("Conduit passed the user's words to \(WatchJobAnswer.quoted(title)); the job takes them right after the step it is finishing. Its result still follows on the earlier delegation; don't guess it.", false)
        case .finished(let title):
            return (relay("\(WatchJobAnswer.quoted(title)) had already finished, so this didn't reach it. Ask the user what they want instead."), true)
        case .failed(let message):
            return (relay("That didn't go through (\(message))."), true)
        case .unconfirmed:
            return (relay(WatchJobAnswer.unconfirmedChange), true)
        case .unknownJob:
            return (relay("That didn't go through (that job isn't one this call started)."), true)
        }
    }

    /// The host's plugin predates follow-ups from the Watch.
    static let followUpsUnavailable = relay("That didn't go through (\(WatchJobAnswer.followUpsNeedNewerPlugin)).")

    /// GeminiLiveToolBridge.relayPrompt, as GPTLiveDelegationBridge.relay.
    static func relay(_ notice: String) -> String {
        WatchJobAnswer.updatePrompt(notice)
    }

    /// Leads a delegation's result when the user kept talking after asking
    /// for it (#379): what they said since comes first. The phone's
    /// GPT-Live call sends the same. Not UI copy.
    static let resultAfterUserNote = "[The user kept talking after asking for this, so this result waited until they finished. If anything they said since hasn't been answered or passed on yet, deal with that first (delegate it if it needs work done). Then say that you have the answer to the earlier request and give what follows, as it asks.]\n\n"

    static let noRequest = relay("No request came through to work on. Ask the user what they want done.")

    /// The call's grant is spent or about to end: a Watch call's access
    /// to Hermes lasts up to half an hour.
    static let grantRanOut = "this call's access to Hermes has run out. The user can end the call and start a new one."
    /// Too little of the grant is left to follow a new job to its result.
    static let grantNearlyOut = "this call has used nearly all its access to Hermes, so it can't follow a new job to its result. The user can end the call and start a new one."

    /// When a delegation can't become a job from the Watch.
    static func notStarted(_ reason: String) -> String {
        relay("The job didn't start: \(reason)")
    }
}
