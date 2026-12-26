// A start belongs to one call and one grant. A transport timeout spends a
// possible job slot, but isn't a receipt. Never infer a match from a title,
// the number of running jobs or the most recent unrelated news item.
import Foundation

struct WatchJobStarts {
    struct Request {
        let grant: String
        let rid: String
        let arguments: [String: Any]
        let retry: Bool
    }

    private(set) var attempts = 0
    private(set) var started = 0
    private(set) var accepted = 0
    private(set) var uncertain = 0
    private(set) var outstanding = Set<String>()
    private var pending = Set<String>()
    private var latest: Request?
    private var unresolved: [String: Request] = [:]
    private var unresolvedWords: [String: String] = [:]
    var reserved: Int { started + accepted + outstanding.union(pending).count }
    var unconfirmed: Bool { !outstanding.isEmpty }

    // Check the user's own words, never a model's rewritten instructions.
    // A bare "try again" means the latest request only; an earlier one is
    // checked only by its own words. Never carry an identity over to a
    // renewed grant (a different replay boundary).
    func needsCheck(_ words: String?) -> Bool {
        guard unconfirmed || !pending.isEmpty else { return false }
        guard let words, !words.isEmpty else { return true }
        return Self.retryWords(words) || unresolvedWords.values.contains(Self.normalized(words))
    }

    private static func retryWords(_ words: String) -> Bool {
        // Whole commands only: “retry that” is not “retry the test tomorrow”.
        let phrase = words.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        let opener = #"^(?:hermes )?(?:(?:can|could|would|will) you )?(?:please )?"#
        let action = #"(?:(?:retry|re try|resend|resubmit)(?: it| that| the job| the request)?|(?:try|run|send|submit|do|check) (?:it |that |this |the job |the request |that job )?(?:again|once more|one more time)|give (?:it|that) another (?:try|go))"#
        if phrase.range(of: opener + action + #"(?: please)?$"#, options: .regularExpression) != nil { return true }
        return otherRetries.contains(phrase)
    }

    // Whole utterances too, with the polite forms people say. Unlisted
    // wording is new work, so a phrase that names a task stays out.
    private static let otherRetries: Set<String> = [
        "再试", "再试一次", "再试一次吧", "再试一下", "请再试一次", "重试", "重试一下", "再試", "再試一次", "再試一次吧", "請再試一次",
        "もう一度", "もう一度お願いします", "もう一度やって", "もう一度試して", "もう一度チェックして", "もう一度確認して",
        "다시", "다시 해줘", "다시 해 줘", "다시 해주세요", "다시 해 주세요", "다시 시도해줘", "다시 시도해 줘",
        "noch mal", "nochmal", "noch einmal", "noch mal bitte", "nochmal bitte", "noch einmal bitte", "bitte noch mal", "bitte nochmal",
        "versuch es noch mal", "versuch es nochmal", "versuche es noch einmal",
        "réessaie", "réessayez", "réessaie s il te plaît", "réessayez s il vous plaît", "essaie encore", "encore une fois",
        "de nuevo", "de nuevo por favor", "otra vez", "otra vez por favor", "inténtalo de nuevo", "inténtalo otra vez",
        "outra vez", "outra vez por favor", "de novo", "tente novamente", "tente de novo", "tenta outra vez",
        "di nuovo", "ancora una volta", "riprova", "riprova per favore", "prova di nuovo",
        "ещё раз", "еще раз", "ещё раз пожалуйста", "еще раз пожалуйста", "попробуй ещё раз", "попробуй еще раз",
        "tekrar", "tekrar dene", "tekrar dener misin", "lütfen tekrar dene",
        "coba lagi", "tolong coba lagi", "ponownie", "spróbuj ponownie", "jeszcze raz", "jeszcze raz proszę",
    ]

    private static func normalized(_ words: String) -> String {
        // A transcript's commas and spacing vary between takes of the same
        // words. A separator between two digits is part of the number: 1.5
        // is neither 15 nor 1 5.
        let mark = #"[\s,.;:!?…、。，．；：！？]+"#
        let spaced = words.replacingOccurrences(of: #"(?<![0-9])"# + mark + "|" + mark + #"(?![0-9])"#, with: " ", options: .regularExpression)
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        return spaced.split(whereSeparator: \.isWhitespace).joined(separator: " ").trimmingCharacters(in: trim).lowercased()
    }

    mutating func begin(grant: String, spoken: String?, arguments: [String: Any]) -> Request {
        let request = Request(grant: grant, rid: WatchToolSeal.newRequestID(), arguments: arguments, retry: false)
        latest = Request(grant: grant, rid: request.rid, arguments: [:], retry: true)
        // The job text can be rewritten, routed, clipped or carry a marked
        // transcript. Compare speech with speech, never with that envelope.
        unresolved[request.rid] = latest
        if let spoken, case let words = Self.normalized(spoken), !words.isEmpty { unresolvedWords[request.rid] = words }
        pending.insert(request.rid)
        attempts += 1
        return request
    }

    // The request whose own words these are, when only one unconfirmed
    // request has them; else the latest, when it's the only one left.
    // Anything less certain is a guess, so nil.
    mutating func retry(grant: String, spoken: String?) -> Request? {
        guard pending.isEmpty else { return nil }
        let words = Self.normalized(spoken ?? "")
        let named = unresolvedWords.filter { $0.value == words && outstanding.contains($0.key) }
        let target: Request?
        if named.count == 1, let rid = named.keys.first {
            target = unresolved[rid]
        } else if let latest, outstanding == [latest.rid] {
            target = latest
        } else {
            target = nil
        }
        guard let target, target.grant == grant else { return nil }
        pending.insert(target.rid)
        attempts += 1
        return target
    }

    /// The start the user asks about again, for a warning said while it's
    /// still going: the only one with these words, else the latest.
    func asked(_ words: String?) -> String? {
        let words = Self.normalized(words ?? "")
        let named = unresolvedWords.filter { $0.value == words }
        if let rid = named.keys.first { return named.count == 1 ? rid : nil }
        return latest?.rid
    }

    enum Warned { case stands, answered, settled }

    /// What `request`'s answer leaves of a warning about the start `rid`.
    /// Another start's answer never stands in for its own (issue 5163).
    func warned(about rid: String?, answered request: Request) -> Warned {
        if unconfirmed { return .stands }
        if rid == request.rid { return .answered }
        return pending.isEmpty ? .settled : .stands
    }

    // `accepted` confirms host custody, not a running gateway turn. A
    // failed receipt check says nothing about the original dispatch.
    @discardableResult
    mutating func finish(_ request: Request, _ outcome: WatchToolRelayClient.Outcome) -> Bool {
        guard pending.remove(request.rid) != nil else { return false }
        if outcome.startUnconfirmed {
            uncertain += 1
            outstanding.insert(request.rid)
            return true
        }
        if case .answered(let body) = outcome {
            let status = WatchJobAnswer.result(body: body)["status"]
            if status == "started" { started += 1 }
            if status == "accepted" { accepted += 1 }
        }
        outstanding.remove(request.rid)
        unresolvedWords[request.rid] = nil
        unresolved[request.rid] = nil
        if latest?.rid == request.rid { latest = nil }
        return false
    }

    static let warning = "The job's start is unconfirmed. It may already be running. Check the chat before starting another copy."
    static let settled = "Every request before this one has its answer now. No second copy was sent."
    static let unknown = ["status": "unknown", "message": "Tell the user: " + warning + " Do not start another copy."]
}

extension WatchToolRelayClient.Outcome {
    var startUnconfirmed: Bool {
        switch self {
        case .timedOut: return true
        case .unavailable(let reason, let gone, let sent):
            return sent && !WatchBridgeDelegation.grantRanOut(reason: reason, grantGone: gone, sent: sent)
        case .answered(let body):
            // A sealed 500 is the host's catch-all for exceptions, including
            // after submission. Only a refusal rules out a side effect.
            if let status = body["status"] as? Int, (400..<500).contains(status) { return false }
            let result = WatchJobAnswer.result(body: body)
            if result["status"] == "not_started" { return false }
            guard let jobID = body["job_id"] as? String, !jobID.isEmpty else { return true }
            return result["status"] != "started" && result["status"] != "accepted"
        }
    }
}
