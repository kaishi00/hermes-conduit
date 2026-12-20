import Foundation

/// One guest turn's reply as the owner's envelopes place it (design: "No
/// reply is ever silently incomplete").
///
/// Every envelope of a turn carries `n`, counted from 0 with no gaps across
/// stream batches, prompts, done parts and the failed close. Batches are
/// placed by `n`; one already placed is dropped; text after a gap is held,
/// never stitched across it. The close reconciles: the done text, joined
/// from all its parts, replaces whatever streamed, so a reply reads as
/// finished only once its whole text is in. A value type with no clock or
/// I/O, so the desktop's `guestTranscript.ts` runs the same cases.
struct GuestTranscript: Equatable, Sendable {
    /// Silence this long on an open turn with no open prompt asks for a sync.
    static let silence: TimeInterval = 20

    enum State: Equatable, Sendable {
        case arriving
        /// Asked after twice with no answer: the reply is being checked, never Retry yet.
        case checking
        case done(usage: GuestJSON?)
        case failed(code: String, tools: [LostTool]?)
        /// The owner's Hermes or plugin restarted mid-turn; its tools are sorted done, failed or unknown.
        case lost(tools: [LostTool])

        var isClosed: Bool {
            switch self {
            case .arriving, .checking: false
            case .done, .failed, .lost: true
            }
        }
    }

    /// A tool of a turn that didn't finish: `state` is done, failed or unknown.
    struct LostTool: Equatable, Sendable, Codable {
        let name: String
        let state: String
    }

    /// Tool progress as it streamed: `state` is started, completed or failed.
    struct ToolStep: Equatable, Sendable {
        let name: String
        var state: String
    }

    struct Prompt: Equatable, Sendable, Identifiable {
        let id: String
        let kind: String
        let text: String
        let choices: [String]
        var answered: String?
    }

    let turn: String
    private(set) var state: State = .arriving
    private(set) var prompts: [Prompt] = []
    /// The reply's pictures and files and the cards it showed, from the done's last part (stage 3).
    private(set) var files: [GuestFile] = []
    private(set) var cards: GuestCards?

    private var stream: [Int: [GuestJSON]] = [:]
    private var placed: Set<Int> = []
    private var doneParts: [Int: String] = [:]
    private var doneCount: Int?
    private var doneUsage: GuestJSON?
    private var doneText: String?
    /// A failure that arrived past a gap: held until the missing batches come in, so the gap is synced.
    private struct Failure: Equatable {
        let code: String
        let tools: [LostTool]?
    }
    private var pendingFailure: Failure?
    /// A failed close held behind a gap hasn't been applied yet (used by tests).
    var hasPendingFailure: Bool { pendingFailure != nil }
    /// A closed reply's text, restored from a relaunch (done text lives in doneText).
    private var closedText: String?

    init(turn: String) {
        self.turn = turn
    }

    /// A closed turn restored from disk: its reply, state, files and cards.
    init(turn: String, kept: GuestKeptTurn) {
        self.turn = turn
        self.files = kept.files
        self.cards = kept.cards
        switch kept.state {
        case .done:
            doneText = kept.reply
            state = .done(usage: nil)
        case .failed(let code, let tools):
            closedText = kept.reply
            state = .failed(code: code, tools: tools)
        case .lost(let tools):
            closedText = kept.reply
            state = .lost(tools: tools)
        }
    }

    // MARK: - Reading

    /// The highest n with every n from 0 to it placed, or -1. A sync asks for what comes after it.
    var lastContiguousN: Int {
        var n = -1
        while placed.contains(n + 1) { n += 1 }
        return n
    }

    /// Something after a missing n has arrived.
    var hasGap: Bool { (placed.max() ?? -1) > lastContiguousN }

    /// The reply's text: the done text once it's whole, else what streamed up to the first gap.
    var text: String {
        if let doneText { return doneText }
        if let closedText { return closedText }
        return contiguousItems.compactMap { $0["t"]?.string == "delta" ? $0["text"]?.string : nil }.joined()
    }

    /// Tool progress up to the first gap, one row per tool in the order each started.
    var tools: [ToolStep] {
        var steps: [ToolStep] = []
        for item in contiguousItems where item["t"]?.string == "tool" {
            guard let name = item["name"]?.string, let state = item["state"]?.string else { continue }
            if state != "started", let open = steps.lastIndex(where: { $0.name == name && $0.state == "started" }) {
                steps[open].state = state
            } else {
                steps.append(ToolStep(name: name, state: state))
            }
        }
        return steps
    }

    /// The prompt still waiting for this device's answer.
    var openPrompt: Prompt? { state.isClosed ? nil : prompts.last { $0.answered == nil } }

    /// Whether to ask the owner where this turn stands (Recover or Reconnect).
    func needsSync(now: Date, lastHeard: Date) -> Bool {
        if state.isClosed { return false }
        if hasGap || (doneCount != nil && doneText == nil) { return true }
        if openPrompt != nil { return false }
        return now.timeIntervalSince(lastHeard) >= Self.silence
    }

    private var contiguousItems: [GuestJSON] {
        let last = lastContiguousN
        guard last >= 0 else { return [] }
        return (0...last).flatMap { stream[$0] ?? [] }
    }

    // MARK: - Placing

    /// Places one of the turn's envelopes. False when it was already placed, isn't this turn's, or
    /// doesn't read as its kind; nothing changes then.
    @discardableResult
    mutating func place(kind: String, body: GuestJSON) -> Bool {
        guard body["turn"]?.string == turn, let n = body["n"]?.int, n >= 0, !placed.contains(n) else { return false }
        switch kind {
        case "guest.stream":
            guard let items = body["items"]?.array, !items.isEmpty else { return false }
            stream[n] = items
        case "guest.prompt":
            guard let id = body["prompt"]?.string, let promptKind = body["kind"]?.string,
                  let text = body["text"]?.string, let choices = body["choices"]?.array?.compactMap(\.string) else { return false }
            if !prompts.contains(where: { $0.id == id }) {
                prompts.append(Prompt(id: id, kind: promptKind, text: text, choices: choices, answered: nil))
            }
        case "guest.done":
            guard let text = body["text"]?.string else { return false }
            let part = body["part"]?.int ?? 0
            let parts = body["parts"]?.int ?? 1
            guard parts >= 1, (0..<parts).contains(part), doneCount == nil || doneCount == parts else { return false }
            doneCount = parts
            doneParts[part] = text
            if let usage = body["usage"] { doneUsage = usage }
            if part == parts - 1 {
                files = GuestFile.rows(body["files"])
                cards = GuestCards(body["cards"])
            }
            if doneParts.count == parts, !state.isClosed {
                doneText = (0..<parts).map { doneParts[$0] ?? "" }.joined()
                state = .done(usage: doneUsage)
            }
        case "guest.failed":
            guard let code = body["code"]?.string else { return false }
            let tools = body["tools"]?.array?.compactMap { tool -> LostTool? in
                guard let name = tool["name"]?.string, let state = tool["state"]?.string else { return nil }
                return LostTool(name: name, state: state)
            }
            placed.insert(n)
            if hasGap {
                // Batches before the failure are missing: close only once they're in, so sync asks for them.
                if !state.isClosed, pendingFailure == nil { pendingFailure = Failure(code: code, tools: tools) }
            } else if !state.isClosed {
                state = code == "lost" ? .lost(tools: tools ?? []) : .failed(code: code, tools: tools)
            }
            return true
        default:
            return false
        }
        placed.insert(n)
        if state.isClosed { pendingFailure = nil }
        if let failure = pendingFailure, !hasGap, !state.isClosed {
            pendingFailure = nil
            state = failure.code == "lost" ? .lost(tools: failure.tools ?? []) : .failed(code: failure.code, tools: failure.tools)
        }
        return true
    }

    /// This device answered a prompt.
    mutating func answered(prompt: String, choice: String) {
        guard let index = prompts.firstIndex(where: { $0.id == prompt }) else { return }
        prompts[index].answered = choice
    }

    /// Two syncs went unanswered: "Checking on this reply…".
    mutating func markChecking() {
        if state == .arriving { state = .checking }
    }

    /// The owner answered again: back to arriving.
    mutating func heard() {
        if state == .checking { state = .arriving }
    }

    /// The owner's ledger doesn't have this turn and sending it again didn't take.
    mutating func fail(code: String) {
        if !state.isClosed {
            state = .failed(code: code, tools: nil)
            pendingFailure = nil
        }
    }
}
