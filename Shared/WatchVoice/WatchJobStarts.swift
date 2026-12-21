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
    private var unresolvedWords: [String: String] = [:]
    var reserved: Int { started + accepted + outstanding.union(pending).count }
    var unconfirmed: Bool { !outstanding.isEmpty }

    // Check the user's own words, never a model's rewritten instructions.
    // Only the latest unresolved request can be retried. Never carry its
    // identity over to a renewed grant (a different replay boundary).
    func needsCheck(_ words: String?) -> Bool {
        guard unconfirmed || !pending.isEmpty else { return false }
        guard let words, !words.isEmpty else { return true }
        return Self.retryWords(words) || unresolvedWords.values.contains(Self.normalized(words))
    }

    private static func retryWords(_ words: String) -> Bool {
        words.range(of: #"\b(retry|re-try|(?:try|run|send|submit|do|check) (?:it |that |this |the job |the request |that job )?(?:again|once more|one more time)|give (?:it|that) another (?:try|go)|resend|resubmit)\b|再试|重试|再試|もう一度|다시|noch mal|nochmal|réessaie|de nuevo|outra vez|di nuovo|ещё раз|еще раз|tekrar|coba lagi|ponownie"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func normalized(_ words: String) -> String {
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        return words.trimmingCharacters(in: trim).lowercased()
    }

    mutating func begin(grant: String, arguments: [String: Any]) -> Request {
        let request = Request(grant: grant, rid: WatchToolSeal.newRequestID(), arguments: arguments, retry: false)
        latest = Request(grant: grant, rid: request.rid, arguments: [:], retry: true)
        if let task = arguments["instructions"] as? String {
            unresolvedWords[request.rid] = Self.normalized(task.components(separatedBy: WatchBridgeDelegation.contextMarker)[0])
        }
        pending.insert(request.rid)
        attempts += 1
        return request
    }

    mutating func retry(grant: String) -> Request? {
        guard let latest, latest.grant == grant, pending.isEmpty,
              outstanding == [latest.rid] else { return nil }
        pending.insert(latest.rid)
        attempts += 1
        return latest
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
            if body["status"] as? String == "started" { started += 1 }
            if body["status"] as? String == "accepted" { accepted += 1 }
        }
        outstanding.remove(request.rid)
        unresolvedWords[request.rid] = nil
        if latest?.rid == request.rid { latest = nil }
        return false
    }

    static let warning = "The job's start is unconfirmed. It may already be running. Check the chat before starting another copy."
    static let unknown = ["status": "unknown", "message": "Tell the user: " + warning + " Do not start another copy."]
}

extension WatchToolRelayClient.Outcome {
    var startUnconfirmed: Bool {
        switch self {
        case .timedOut: return true
        case .unavailable(let reason, let gone, let sent):
            return sent && !WatchBridgeDelegation.grantRanOut(reason: reason, grantGone: gone, sent: sent)
        case .answered(let body):
            if let status = body["status"] as? Int, (400..<500).contains(status) { return false }
            let result = WatchJobAnswer.result(body: body)
            if result["status"] == "not_started" { return false }
            guard let jobID = body["job_id"] as? String, !jobID.isEmpty else { return true }
            return result["status"] != "started" && result["status"] != "accepted"
        }
    }
}
