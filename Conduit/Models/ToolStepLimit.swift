import Foundation

/// How long a running step can last, when its own arguments say so
/// (desktop issue 2690): a wait's length or a command's time limit. A most,
/// never a promise: a message, or the process ending, cuts a wait short.
/// The desktop's twin is `stepLimit.ts`.
struct ToolStepLimit: Codable, Equatable {
    var seconds: TimeInterval
    /// A wait on purpose, which the bar is for; a command's limit only
    /// shows once it has run a while.
    var isWait = false

    /// Most commands end long before their limit: a bar for each would only
    /// flash by.
    static let commandShowsAfter: TimeInterval = 5
    /// Hermes runs a foreground command asked for longer than this in the
    /// background (FOREGROUND_MAX_TIMEOUT, tools/terminal_tool.py).
    private static let foregroundMax: TimeInterval = 600
    /// Past a year is no limit worth saying, and a huge number can't be
    /// written as a time (`Duration` traps).
    private static let longest: TimeInterval = 365 * 24 * 3600

    func shows(after elapsed: TimeInterval) -> Bool {
        isWait || elapsed >= Self.commandShowsAfter
    }

    /// The limit of a call: the one the host says applies (`deadline_s` in
    /// tool.start, from a Hermes that sends it), else the one its arguments
    /// give. With neither, Hermes uses its host's own, which the app isn't
    /// told, so nothing is guessed.
    static func of(toolName: String, arguments: Any?, deadline: Double? = nil) -> ToolStepLimit? {
        let given = record(arguments)
        let isWaitAction = given?["action"] as? String == "wait"
        if let applies = positive(deadline) {
            return ToolStepLimit(seconds: applies, isWait: toolName == "wait" || isWaitAction)
        }
        guard let given else { return nil }
        switch toolName {
        // Hermes' process tool, and the name older hosts have for it.
        case "process_manage", "process":
            guard isWaitAction, let seconds = positive(given["timeout"]) else { return nil }
            return ToolStepLimit(seconds: seconds, isWait: true)
        // A timed, interruptible wait some Hermes builds add.
        case "wait":
            return positive(given["seconds"]).map { ToolStepLimit(seconds: $0, isWait: true) }
        case "terminal":
            guard given["background"] as? Bool != true,
                  let seconds = positive(given["timeout"]), seconds <= foregroundMax else { return nil }
            return ToolStepLimit(seconds: seconds)
        default:
            return nil
        }
    }

    /// Whether a command was asked to finish in its step and went on in the
    /// background instead: a message came while it ran, its time limit was
    /// over the cap, it ended in `&`, or the build says why it moved. One
    /// started there on purpose isn't: nothing moved.
    static func movedToBackground(toolName: String, output: String?) -> Bool {
        // Such an answer is short; a long log is never parsed for this.
        guard toolName == "terminal", let output, output.utf8.count < 20_000,
              output.contains("session_id"), let answer = record(output),
              let session = answer["session_id"] as? String, !session.isEmpty else { return false }
        return answer["status"] as? String == "yielded_to_background"
            || isSet(answer["promoted_from_foreground"])
            || isSet(answer["auto_backgrounded"])
            || isSet(answer["background_reason"])
    }

    private static func isSet(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let text = value as? String {
            return !["", "false", "no", "0"].contains(text.trimmingCharacters(in: .whitespaces).lowercased())
        }
        return false
    }

    /// Arguments as an object, or as the JSON text of one.
    private static func record(_ value: Any?) -> [String: Any]? {
        if let object = value as? [String: Any] { return object }
        guard let text = value as? String,
              text.drop(while: \.isWhitespace).first == "{" else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    private static func positive(_ value: Any?) -> TimeInterval? {
        guard let number = value as? Double, number > 0, number <= longest else { return nil }
        return number
    }
}

/// How far a running call says it is (`tool.progress`, an MCP server's own
/// progress notifications).
struct ToolStepProgress: Codable, Equatable {
    /// 0 to 1 in whole percents, so a chatty tool redraws only when the
    /// number changes; nil when the tool gave no total.
    var fraction: Double?
    var message: String?

    /// What an event says, or nil when it's nothing to draw.
    init?(progress: Double?, total: Double?, percent: Double?, message: String?) {
        var share: Double?
        if let percent, percent.isFinite {
            share = percent / 100
        } else if let progress, let total, progress.isFinite, total.isFinite, total > 0 {
            share = progress / total
        }
        fraction = share.map { (min(1, max(0, $0)) * 100).rounded() / 100 }
        let words = (message ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        self.message = words.isEmpty ? nil : String(words.prefix(300))
        if fraction == nil, self.message == nil { return nil }
    }

    /// Words alone keep the share it last gave, and a share its last words.
    func merged(over earlier: ToolStepProgress?) -> ToolStepProgress {
        var merged = self
        merged.fraction = fraction ?? earlier?.fraction
        merged.message = message ?? earlier?.message
        return merged
    }
}

/// What a running step's bar is drawn from: its own word on how far it is,
/// else the longest it can last.
struct ToolStepBar: Equatable {
    var fraction: Double?
    var limit: ToolStepLimit?
    var startedAt: Date?

    init?(_ tool: ToolActivity, timestamp: String) {
        guard tool.status == .running else { return nil }
        if let fraction = tool.progress?.fraction {
            self.fraction = fraction
        } else if let limit = tool.limit, let start = MessageTimestampFormatter.date(from: timestamp) {
            self.limit = limit
            startedAt = start
        } else {
            return nil
        }
    }

    /// Its words: "40%" by its own word, else "up to 1m 30s", in full for
    /// VoiceOver.
    @MainActor
    func words(spoken: Bool = false) -> String? {
        if let fraction {
            return fraction.formatted(.percent.precision(.fractionLength(0)).locale(AppLocalization.formattingLocale))
        }
        // Rounded up: a wait of 1.4 s can last longer than 1 s.
        guard let seconds = limit?.seconds.rounded(.up),
              let time = spoken ? ChatStepTiming.spokenText(seconds) : ChatStepTiming.text(seconds) else { return nil }
        return AppLocalization.string("up to \(time)", table: .chat)
    }

    /// How full the bar is at `now`; nil while there's nothing to show yet.
    /// Full past the limit, as the host can take a moment to answer.
    func share(at now: Date) -> Double? {
        if let fraction { return fraction }
        guard let limit, let startedAt else { return nil }
        let elapsed = max(0, now.timeIntervalSince(startedAt))
        return limit.shows(after: elapsed) ? min(1, elapsed / limit.seconds) : nil
    }
}
