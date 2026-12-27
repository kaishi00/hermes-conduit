//
//  AuthorityQueue.swift
//  Conduit
//
//  A chat's queue on the gateway's own listener (the Webapp, `hermes
//  webapp`): every send joins it, a send into a running turn waits there as
//  `queued`, and a turn a gateway restart cut off is `unknown` and holds
//  every later message until someone discards it. Hermes lists it as the
//  chat's `pending` (in `session.resume` and in the `session.info` it pushes
//  on every change); `hermes dashboard` has no such list.
//

import Combine
import Foundation

/// One row of a chat's `pending` list (Hermes' PendingAdmission).
struct QueuedPrompt: Equatable, Identifiable {
    enum Status: String {
        /// Waiting its turn.
        case queued
        /// Its turn runs now (or it went into the running turn).
        case started
        /// Its turn was cut off by a gateway restart: nothing after it runs
        /// until it is discarded.
        case unknown
        /// Settled.
        case terminal
    }

    /// Hermes' id for the admission, which the queue verbs name.
    let admissionID: String
    /// The id the send went with (Conduit's `submission_id`).
    let inputID: String
    let text: String
    let status: Status
    /// The turn it ran as; a lost turn's discard names it.
    let executionGeneration: Int?
    /// Place in line.
    let sequence: Int
    /// `prompt.steer_queued` (Send now) is served for it.
    let canSendNow: Bool
    /// `prompt.replace_queued` (Edit) is served for it.
    let canEdit: Bool
    /// On its way into the running turn.
    let steering: Bool
    /// The gateway queued it, not a person: a standing goal's next turn, a
    /// background process's results, a plugin's or bot's wake. Hermes says
    /// so (`automation`, or a `hidden` row no client shows as the user's,
    /// v0.23.6+); before that, a goal's continuation is told by its words.
    let automated: Bool

    var id: String { admissionID }

    /// The words Hermes opens a standing goal's next turn with
    /// (hermes_cli/goals.py, CONTINUATION_PROMPT_TEMPLATE and its kin).
    static let goalContinuationPrefix = "[Continuing toward your standing goal"

    init(
        admissionID: String, inputID: String = "", text: String, status: Status,
        executionGeneration: Int? = nil, sequence: Int = 0,
        canSendNow: Bool = false, canEdit: Bool = false, steering: Bool = false,
        automated: Bool? = nil
    ) {
        self.admissionID = admissionID
        self.inputID = inputID
        self.text = text
        self.status = status
        self.executionGeneration = executionGeneration
        self.sequence = sequence
        self.canSendNow = canSendNow
        self.canEdit = canEdit
        self.steering = steering
        self.automated = automated ?? text.hasPrefix(Self.goalContinuationPrefix)
    }

    init?(object: [String: AnyCodable]) {
        guard let admissionID = object["admission_id"]?.stringValue, !admissionID.isEmpty,
              let status = object["status"]?.stringValue.flatMap(Status.init(rawValue:)) else { return nil }
        let controls = Set((object["controls"]?.arrayValue ?? []).compactMap(\.stringValue))
        self.init(
            admissionID: admissionID,
            inputID: object["input_id"]?.stringValue ?? "",
            text: object["text"]?.stringValue ?? "",
            status: status,
            executionGeneration: HermesClient.exactIntValue(object["execution_generation"]),
            sequence: HermesClient.exactIntValue(object["sequence"]) ?? 0,
            canSendNow: controls.contains("steer"),
            canEdit: controls.contains("replace"),
            steering: object["steering"]?.boolValue == true,
            // Hermes' own word wins, false included; the goal's prefix
            // only speaks for a Hermes that says nothing.
            automated: object["display_kind"]?.stringValue == "hidden" ? true : object["automation"]?.boolValue
        )
    }

    /// The rows a snapshot that says nothing runs and nothing holds the
    /// queue is about to start: its waiting rows, when no turn has
    /// started and none was cut off. Hermes admits every send as queued,
    /// publishes the queue, then starts its head and publishes again
    /// (gateway/session_authority.py `_admitted`, `_schedule`), so a send
    /// into an idle chat is listed waiting for a moment first.
    static func startingRows(in rows: [QueuedPrompt]) -> [QueuedPrompt] {
        guard !rows.contains(where: { $0.status == .started || $0.status == .unknown }) else { return [] }
        return rows.filter { $0.status == .queued && !$0.steering }
    }

    /// The chat's queue from a snapshot's `pending`, oldest first; nil when
    /// the snapshot has no such list (the dashboard's, or a `session.info`
    /// that isn't about the queue), which says nothing about it.
    static func list(from value: AnyCodable?) -> [QueuedPrompt]? {
        guard let rows = value?.arrayValue else { return nil }
        return rows.compactMap { $0.objectValue.flatMap(QueuedPrompt.init(object:)) }
            .sorted { $0.sequence < $1.sequence }
    }
}

/// The queue as the dock draws it: in line order, a run of automated rows
/// with the same words folds into one entry with its count (a standing
/// goal's continuations, a background result repeated), every row kept in
/// it and in its place. The user's own rows never fold, even when they
/// repeat, since each is something the user chose to send.
struct QueuedPromptGroup: Equatable, Identifiable {
    let rows: [QueuedPrompt]

    var id: String { rows.first?.admissionID ?? "" }
    var first: QueuedPrompt { rows[0] }
    var count: Int { rows.count }
    var automated: Bool { first.automated }

    static func grouped(_ rows: [QueuedPrompt]) -> [QueuedPromptGroup] {
        var groups: [[QueuedPrompt]] = []
        for row in rows {
            if row.automated, let last = groups.last?.last, last.automated, last.text == row.text {
                groups[groups.count - 1].append(row)
            } else {
                groups.append([row])
            }
        }
        return groups.map(QueuedPromptGroup.init(rows:))
    }
}

/// What a queue verb's receipt says (Hermes' AdmissionReceipt).
struct QueuedPromptReceipt: Equatable {
    let admissionID: String
    let status: QueuedPrompt.Status?
    /// `cancelled`, `interrupted`, … once settled.
    let outcome: String?

    init(object: [String: AnyCodable]) {
        admissionID = object["admission_id"]?.stringValue ?? ""
        status = object["status"]?.stringValue.flatMap(QueuedPrompt.Status.init(rawValue:))
        outcome = object["outcome"]?.stringValue
    }
}

/// The open chat's queue, for the dock above the composer. Kept apart from
/// AppState so a queue change redraws the dock, not the chat.
@MainActor
final class AuthorityQueueStore: ObservableObject {
    /// The chat the rows belong to (its runtime id).
    @Published private(set) var sessionID: String?
    /// Every row Hermes listed, oldest first.
    @Published private(set) var rows: [QueuedPrompt] = []
    /// Rows with an action on its way: their buttons wait.
    @Published private(set) var working: Set<String> = []
    /// Why the last action didn't go, until the next action or another chat.
    @Published var notice: String?
    /// The rows come from the notifier plugin's read of the gateway's queue
    /// on `hermes dashboard` (ChatLiveWork), which serves none of the
    /// queue's verbs: they show, with nothing to do on them (Eric, 2026-11-27).
    @Published private(set) var readOnly = false

    /// Rows about to start (`QueuedPrompt.startingRows`): they aren't
    /// shown waiting, and a send of the user's among them stays in the
    /// transcript, until they've waited `startingGrace`.
    @Published private(set) var starting: Set<String> = []
    /// The user's sends that stop a running turn and go next, oldest first.
    /// Hermes lists one waiting until that turn has ended, so it counts as
    /// about to start too, by its submission id (its receipt can come after
    /// the push).
    private(set) var stoppingSends: [HermesClient.PromptReceipt] = []
    /// `starting` holds only such sends: the turn they stop still runs.
    private(set) var startsBehindTurn = false
    /// Counts applies: each starting row's grace runs from the apply that
    /// first listed it so (`startingSince`), whatever is applied after.
    private(set) var applyGeneration = 0
    private var startingSince: [String: Int] = [:]
    /// Rows whose grace lapsed: they wait, and a later push that would
    /// start them doesn't hide them again.
    private var waitedPastGrace: Set<String> = []

    /// How long a starting row may wait before it shows as waiting.
    static let startingGrace: Duration = .seconds(1)

    /// Messages waiting their turn.
    var queued: [QueuedPrompt] {
        rows.filter { $0.status == .queued && !$0.steering && !starting.contains($0.admissionID) }
    }
    /// Turns a restart cut off.
    var lost: [QueuedPrompt] { rows.filter { $0.status == .unknown } }
    var isEmpty: Bool { queued.isEmpty && lost.isEmpty }

    /// `starting`: the rows came in a snapshot that starts them
    /// (`SessionRuntimeSnapshot.startsQueuedPrompts`).
    func apply(_ rows: [QueuedPrompt], for sessionID: String, readOnly: Bool = false, starting: Bool = false) {
        applyGeneration &+= 1
        if self.sessionID != sessionID {
            self.sessionID = sessionID
            working = []
            notice = nil
            waitedPastGrace = []
            startingSince = [:]
        }
        if self.readOnly != readOnly { self.readOnly = readOnly }
        waitedPastGrace.formIntersection(Set(rows.map(\.admissionID)))
        var startingIDs = starting ? Set(QueuedPrompt.startingRows(in: rows).map(\.admissionID)) : []
        // Only while the turn it stops is listed: with none (a Stop holding
        // the queue, say), it really waits.
        if rows.contains(where: { $0.status == .started && !$0.steering }) {
            let submissions = Set(stoppingSends.filter(\.stopsTurn).compactMap(\.submissionID))
            startingIDs.formUnion(rows.filter { $0.status == .queued && submissions.contains($0.inputID) }.map(\.admissionID))
        }
        startingIDs.subtract(waitedPastGrace)
        startsBehindTurn = !starting && !startingIDs.isEmpty
        setStarting(startingIDs)
        guard self.rows != rows else { return }
        self.rows = rows
        // A row Hermes no longer lists has nothing left to wait for.
        working.formIntersection(Set(rows.map(\.admissionID)))
    }

    /// Another chat opened, or the socket isn't the authority's.
    func clear() {
        applyGeneration &+= 1
        guard sessionID != nil || !rows.isEmpty || notice != nil || readOnly || !starting.isEmpty else { return }
        sessionID = nil
        rows = []
        working = []
        notice = nil
        readOnly = false
        setStarting([])
        waitedPastGrace = []
        stoppingSends = []
        startsBehindTurn = false
    }

    private func setStarting(_ ids: Set<String>) {
        startingSince = startingSince.filter { ids.contains($0.key) }
        for id in ids where startingSince[id] == nil { startingSince[id] = applyGeneration }
        if starting != ids { starting = ids }
    }

    /// The grace that began with the apply numbered `generation` is over:
    /// the rows starting since then or before wait after all, and show as
    /// waiting. True when any did.
    func startingGraceLapsed(generation: Int) -> Bool {
        let lapsed = starting.filter { startingSince[$0, default: 0] <= generation }
        guard !lapsed.isEmpty else { return false }
        waitedPastGrace.formUnion(lapsed)
        setStarting(starting.subtracting(lapsed))
        return true
    }

    func noteStoppingSend(_ receipt: HermesClient.PromptReceipt) {
        stoppingSends = stoppingSends.suffix(7) + [receipt]
    }

    /// The send that stops a turn, when `admissionID` is its: by its receipt
    /// or its row, or, when neither has come, as the one whose place Hermes
    /// hasn't said (it runs before anything waiting). That last one is a
    /// guess (`guessedStart`), made once: the receipt still names its own.
    func stoppingSend(starting admissionID: String) -> HermesClient.PromptReceipt? {
        let sends = stoppingSends.filter(\.stopsTurn)
        if let named = sends.first(where: { $0.admissionID == admissionID }) { return named }
        if let row = row(admissionID) { return sends.first { $0.submissionID == row.inputID } }
        return sends.first { send in
            send.admissionID == nil && send.guessedStart == nil && !rows.contains { $0.inputID == send.submissionID }
        }
    }

    func row(_ admissionID: String) -> QueuedPrompt? {
        rows.first { $0.admissionID == admissionID }
    }

    func setWorking(_ admissionID: String, _ isWorking: Bool) {
        if isWorking { working.insert(admissionID) } else { working.remove(admissionID) }
    }

    /// A row the user just acted on leaves the dock at once; the next push
    /// from Hermes is the truth either way.
    func drop(_ admissionID: String) {
        let inputID = row(admissionID)?.inputID
        stoppingSends.removeAll { $0.admissionID == admissionID || (inputID != nil && $0.submissionID == inputID) }
        rows.removeAll { $0.admissionID == admissionID }
        working.remove(admissionID)
        // Withdrawn: its grace has nothing left to decide. The rest keep theirs.
        setStarting(starting.subtracting([admissionID]))
    }

    /// A row whose turn started leaves the queue. The rest no longer start
    /// now: they wait behind its turn, and their grace ends, or its lapse
    /// would read that turn as no turn at all. So also when the row had
    /// waited past its own grace, or was never listed; only a turn being
    /// stopped for them, named again, ends nothing. True when it did.
    @discardableResult
    func started(_ admissionID: String) -> Bool {
        let endsGrace = !starting.isEmpty && (!startsBehindTurn || row(admissionID)?.status == .queued)
        drop(admissionID)
        guard endsGrace else { return false }
        waitedPastGrace.formUnion(starting)
        setStarting([])
        return true
    }

    /// `other`'s queue as it stands, its rows about to start and those
    /// whose grace lapsed included (a chat leaving the screen).
    func take(from other: AuthorityQueueStore) {
        guard let sessionID = other.sessionID else { return }
        apply(other.rows, for: sessionID, readOnly: other.readOnly)
        waitedPastGrace = other.waitedPastGrace
        setStarting(other.starting)
        stoppingSends = other.stoppingSends
        startsBehindTurn = other.startsBehindTurn
        // Not `working`: an action in flight finishes on the store it began
        // on, so a copy here would never clear.
        notice = other.notice
    }
}
