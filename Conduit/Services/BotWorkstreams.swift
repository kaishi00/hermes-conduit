import Foundation

/// A bot's work as its Bot Chat coordinates it (Bot workstreams, in the
/// notifier's conduit_push plugin): the workstreams it started, hidden
/// chats of its own named W1, W2, and its asks to other bots and theirs to
/// it (A1, A2). The plugin's `/workstreams` route lists them; the user's own
/// actions on a workstream (Reply, Stop, Continue, Check first) go straight
/// to it there, with no Bot Chat turn, as does how they file it (Pin,
/// Resolve, Reopen).
struct BotWorkItem: Identifiable, Equatable {
    enum Kind: String {
        case workstream
        case askOut = "ask_out"
        case askIn = "ask_in"
    }

    /// What the user can do with the work now, as the plugin says, and how
    /// they can file it (`manage`).
    enum Action: String, CaseIterable {
        case send, stop, `continue`, check
        case pin, unpin, resolve, reopen
        /// Leave alone: the Bot Chat sends it nothing and doesn't stop it in
        /// a turn the user didn't start; `coordinate` hands it back.
        case leaveAlone = "leave_alone", coordinate
        /// Answers the approval its "Needs you" card shows (`approval`).
        case approve, deny
        /// Tells the Bot Chat again of a saved report whose notice it refused
        /// (`retryNoticeID`). It never runs the work again.
        case retryNotification = "retry_notification"
    }

    /// The approval a workstream waits on, as the plugin read it from
    /// Hermes: one named by its request, so an answer reaches only it.
    struct Approval: Equatable {
        let requestID: String
        let command: String
        let description: String
        /// The card shows the whole command as written, so Approve approves
        /// what it showed. False for an empty or cut one: deny only here.
        var isApprovable = true
    }

    /// A line of the workstream's own checklist (`work_progress`).
    struct Step: Equatable, Identifiable {
        enum State: String {
            case done, doing, todo
        }

        let index: Int
        let text: String
        let state: State
        var id: Int { index }
    }

    let ref: String
    let kind: Kind
    let status: String
    // The runtime owns the assignment, not the composer. Its state can lag
    // the socket by a refresh; it never creates or cancels a chat turn.
    let assignmentState: String
    private let reportDeliveryUnconfirmed: Bool
    /// The refused notice of its saved report, which the user can send again
    /// once: a tap names it, so it reaches no other. Nil when none is offered.
    let retryNoticeID: String?
    let coordinatorRows: [Int: WorkstreamBrief.Receipt]
    let title: String
    let goal: String
    /// The workstream's own chat, by its stored id. Empty for an ask.
    let sessionID: String
    let result: String
    let error: String
    /// The tool step it's on while it works ("terminal: command: make").
    let step: String
    /// The other bot of an ask: the one it waits on, or the one asking.
    /// A bot on the user's other Hermes is named with it ("Nahida on Linux").
    let otherBot: String
    /// The user's other Hermes the ask's other bot is on, over a Link they
    /// marked as their own (notifier issue 1617); empty for a bot here.
    let farHermes: String
    /// An ask to the other Hermes has reached that bot's Bot Chat; false
    /// until its receipt comes. Always true for a bot here.
    let isDelivered: Bool
    let checklist: [Step]
    let updatedAt: Date
    /// Resolved: by the user, or by the bot (`work_close`).
    let isClosed: Bool
    let closedAt: Date?
    /// "user" or "bot" while it's resolved.
    let resolvedBy: String
    let isPinned: Bool
    /// The user set it to Leave alone (Edit Bot > Work's Coordination).
    let isLeftAlone: Bool
    /// A restart cut it off during a step that can change things, so it may
    /// or may not have taken effect: Check first is offered.
    let isUncertain: Bool
    let actions: [Action]
    /// Pin or Unpin, Resolve, or Reopen.
    let manage: [Action]
    /// What it's waiting on the user to approve; nil when nothing, or when
    /// only its chat can answer it.
    let approval: Approval?
    /// Its git worktree's branch, for the user to merge; empty when it
    /// works in the folder itself.
    let branch: String
    /// A voice call's job (Bot workstreams M5): "phone" or "watch", the
    /// call that started it and tells the user its result; empty for the
    /// bot's own work.
    let fromCall: String
    /// The bot's own workstream a call kept with its Bot Chat started
    /// ("phone" or "watch"); empty otherwise. The phone follows its job, so
    /// a Stop here stops the call's job too.
    let startedInCall: String
    /// The call that started it, either way: the card's "From a voice call".
    var call: String { fromCall.isEmpty ? startedInCall : fromCall }
    /// The group room it reports back into: the room it was started from,
    /// or last sent to from (room_work in the plugin); empty for work the
    /// Bot Chat hears.
    let room: String
    /// The bot's screen (Bot Screen): "controlling" while it drives it now,
    /// "waiting" while it waits for it, else empty. Apart from when it used
    /// it last, which says nothing about now (Eric 2026-11-05).
    let screen: String
    let screenUsedAt: Date?
    /// What it waits on the user to do on the bot's screen ("Sign in to
    /// GitHub"); empty when nothing.
    let screenAsk: String
    /// Its own turn has ended and this many delegate agents it started
    /// still run (plugin 0.162.1+): it stays Working, waiting for them.
    let awaitedAgentCount: Int
    /// Background processes its chat started that still run (a dev server,
    /// a build; Hermes' process registry, plugin 0.248.0+), whatever its
    /// status: a finished workstream can leave one running (issue 4125).
    let processCount: Int
    /// The model the bot named for it at its start, as the user's words
    /// asked (issue 2788); nil when it runs on the Workstream Model, or
    /// when the row names only a reasoning level.
    let model: BotWorkSettings.Model?

    var id: String { ref }

    init?(row: [String: Any]) {
        guard let ref = row["ref"] as? String, !ref.isEmpty,
              let kind = Kind(rawValue: row["kind"] as? String ?? "") else { return nil }
        self.ref = ref
        self.kind = kind
        status = row["status"] as? String ?? ""
        assignmentState = kind == .workstream ? (row["assignment_state"] as? String ?? "") : ""
        reportDeliveryUnconfirmed = (row["report_delivery_unconfirmed"] as? NSNumber).map {
            AnyCodable.isBoolean($0) && $0.boolValue
        } ?? false
        coordinatorRows = kind == .workstream
            ? WorkstreamBrief.receipts(row["coordinator_rows"])
                .merging(WorkstreamBrief.receipts(row["note_rows"], kinds: ["answer", "peer"])) { _, _ in .init(kind: "", bytes: 0) }
                .merging(WorkstreamBrief.joinedReceipts(row["joined_rows"])) { _, _ in .init(kind: "", bytes: 0) }
            : [:]
        title = (row["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        goal = row["goal"] as? String ?? ""
        sessionID = (row["session_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        result = row["result"] as? String ?? ""
        error = row["error"] as? String ?? ""
        step = row["step"] as? String ?? ""
        otherBot = row["bot"] as? String ?? ""
        farHermes = kind == .workstream ? "" : (row["far"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        isDelivered = kind != .askOut || row["delivered"] as? Bool ?? true
        let rows = row["checklist"] as? [[String: Any]] ?? []
        checklist = rows.enumerated().compactMap { index, line in
            guard let text = line["step"] as? String, !text.isEmpty else { return nil }
            return Step(index: index, text: text, state: Step.State(rawValue: line["state"] as? String ?? "") ?? .todo)
        }
        updatedAt = Date(timeIntervalSince1970: (row["updated_at"] as? NSNumber)?.doubleValue ?? 0)
        isClosed = row["closed"] as? Bool ?? false
        let closed = (row["closed_at"] as? NSNumber)?.doubleValue ?? 0
        closedAt = closed > 0 ? Date(timeIntervalSince1970: closed) : nil
        resolvedBy = row["resolved_by"] as? String ?? ""
        isPinned = row["pinned"] as? Bool ?? false
        isLeftAlone = row["left_alone"] as? Bool ?? false
        isUncertain = row["uncertain"] as? Bool ?? false
        branch = (row["branch"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        fromCall = ["phone", "watch"].contains(row["from_call"] as? String ?? "") ? row["from_call"] as? String ?? "" : ""
        startedInCall = fromCall.isEmpty && ["phone", "watch"].contains(row["call"] as? String ?? "")
            ? row["call"] as? String ?? "" : ""
        screen = ["controlling", "waiting"].contains(row["screen"] as? String ?? "") ? row["screen"] as? String ?? "" : ""
        let used = (row["screen_used_at"] as? NSNumber)?.doubleValue ?? 0
        screenUsedAt = used > 0 ? Date(timeIntervalSince1970: used) : nil
        screenAsk = (row["screen_ask"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        awaitedAgentCount = kind == .workstream ? max(0, (row["agents"] as? NSNumber)?.intValue ?? 0) : 0
        processCount = kind == .workstream ? max(0, (row["processes"] as? NSNumber)?.intValue ?? 0) : 0
        // A level alone names no model of the bot's: the card stays quiet.
        model = kind == .workstream ? BotWorkSettings.Model(row["model"]).flatMap { $0.followsBotChat ? nil : $0 } : nil
        room = kind == .workstream ? (row["room"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        actions = (row["actions"] as? [String] ?? []).compactMap(Action.init(rawValue:))
        manage = (row["manage"] as? [String] ?? []).compactMap(Action.init(rawValue:))
        let noticeID = (row["notification"] as? [String: Any])?["id"] as? String ?? ""
        if kind == .workstream, !isClosed, actions.contains(.retryNotification), !noticeID.isEmpty {
            retryNoticeID = noticeID
        } else {
            retryNoticeID = nil
        }
        if let asked = row["approval"] as? [String: Any], let requestID = asked["request_id"] as? String,
           !requestID.isEmpty {
            let command = asked["command"] as? String ?? ""
            approval = Approval(requestID: requestID, command: command,
                                description: asked["description"] as? String ?? "",
                                isApprovable: (asked["approvable"] as? Bool ?? true)
                                    && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } else {
            approval = nil
        }
    }

    /// Still the bot's or the user's to finish: a restart's cut-off waits
    /// on the user, so it stays with the active work.
    var isActive: Bool {
        // A screen ask keeps a done row in Active until it's answered.
        !isClosed && (["starting", "running", "needs_you", "waiting", "ready", "interrupted"].contains(status)
                      || !screenAsk.isEmpty)
    }

    /// Its turn ended and it waits on something, such as a build or another
    /// bot's answer: the plugin keeps it running, and it reads Waiting.
    var isHeldUp: Bool {
        kind == .workstream && status == "running" && ["waiting", "recovering"].contains(assignmentState)
    }

    var isWorking: Bool { (status == "starting" || status == "running") && !isHeldUp }

    /// Its turn is over and nothing is awaited: its bot still has to read
    /// what it left, so it reads neither Waiting nor Needs you.
    var isForItsBot: Bool {
        kind == .workstream && !isClosed && status == "waiting" && assignmentState == "blocked"
    }

    /// A saved report whose update to Bot Chat was refused or timed out.
    /// Delivery says nothing about the outcome of the work itself.
    var hasUnconfirmedReport: Bool {
        isForItsBot && screenAsk.isEmpty && reportDeliveryUnconfirmed
    }

    /// Waiting on the user: an approval or a question in its chat, or a
    /// restart that left it for them to decide.
    var needsYou: Bool {
        kind == .workstream && !isClosed && (status == "needs_you" || status == "interrupted" || !screenAsk.isEmpty)
    }

    /// What it's doing now: waiting for the delegate agents it started,
    /// else its checklist's step in progress, else the tool step it's on.
    var doing: String? {
        // Put away while it said it needed the user: nothing is going on in it.
        guard !isClosed, isWorking || isHeldUp || status == "needs_you" else { return nil }
        if isWorking || isHeldUp, awaitedAgentCount > 0 {
            return AppLocalization.string("Waiting for \(awaitedAgentCount) background agents")
        }
        // The step it stopped at isn't under way: it reads Waiting.
        if isHeldUp { return nil }
        if let line = checklist.first(where: { $0.state == .doing }) { return line.text }
        return step.isEmpty ? nil : step
    }

    var doneCount: Int { checklist.filter { $0.state == .done }.count }

    /// Where it stands under its chat's title: with a checklist under way,
    /// the step it's on too ("Working · step 2 of 4").
    var titleStatus: String {
        guard isWorking, let doing = checklist.firstIndex(where: { $0.state == .doing }) else { return statusText }
        return AppLocalization.string("\(statusText) · step \(String(doing + 1)) of \(String(checklist.count)) (workstreams)", table: .bots)
    }

    /// The one filing its card shows as a button, opened or not: Mark as
    /// resolved, or Reopen on the Resolved list. Nil while it's still at it
    /// (it's stopped first) and for what the plugin can't take back.
    var filing: Action? { [Action.resolve, .reopen].first { manage.contains($0) } }

    /// Its checklist as the chat's Tasks line draws a plan, so a
    /// workstream's chat shows it the way any chat shows Hermes' own.
    /// Nil when it keeps none.
    var checklistPlan: AgentPlan? {
        guard !checklist.isEmpty else { return nil }
        return AgentPlan(items: checklist.map { line in
            let status: AgentPlanItem.Status
            switch line.state {
            case .done: status = .completed
            // Resolved work isn't under way, whatever step it stopped on.
            case .doing: status = isClosed ? .pending : .inProgress
            case .todo: status = .pending
            }
            return AgentPlanItem(id: "work-\(line.index)", content: line.text, status: status, parent: nil)
        }, revision: nil)
    }

    var shownTitle: String {
        if !title.isEmpty { return title }
        return goal.isEmpty ? ref : goal
    }

    /// Resolved before it finished: it reads as resolved, not by the
    /// status it was left in ("Needs you", "Working").
    var isResolvedUnfinished: Bool {
        isClosed && ["needs_you", "interrupted", "starting", "running", "waiting"].contains(status)
    }

    var statusText: String {
        if isResolvedUnfinished { return AppLocalization.string("Resolved") }
        if kind == .workstream, !isClosed, !screenAsk.isEmpty { return AppLocalization.string("Needs you") }
        switch kind {
        case .askOut:
            switch status {
            case "waiting":
                return isDelivered ? AppLocalization.string("Waiting on \(otherBot)", table: .bots)
                    : AppLocalization.string("Not delivered to \(otherBot) yet", table: .bots)
            case "done": return AppLocalization.string("\(otherBot) answered", table: .bots)
            default: return Self.statusWord(status)
            }
        case .askIn:
            return status == "done" ? AppLocalization.string("Answered") : AppLocalization.string("\(otherBot) asks")
        case .workstream:
            if hasUnconfirmedReport { return AppLocalization.string("Delivery unconfirmed", table: .bots) }
            if isForItsBot { return AppLocalization.string("Bot will check", table: .bots) }
            return Self.statusWord(isHeldUp ? "waiting" : status)
        }
    }

    static func statusWord(_ status: String) -> String {
        switch status {
        case "starting": return AppLocalization.string("Starting")
        case "running": return AppLocalization.string("Working")
        case "needs_you": return AppLocalization.string("Needs you")
        case "ready": return AppLocalization.string("Ready")
        case "done": return AppLocalization.string("Done")
        case "failed": return AppLocalization.string("Failed")
        case "stopped": return AppLocalization.string("Stopped")
        case "interrupted": return AppLocalization.string("Interrupted")
        case "waiting": return AppLocalization.string("Waiting", table: .bots)
        default: return status
        }
    }
}

/// How the user answers a question the bot asked them (work_propose): a
/// yes or no, or one of its choices (plugin 0.189.0+), or Dismiss, which
/// takes it off their list with no answer (plugin 0.195.0+, issue 3105),
/// or the user's own words past its choices or its yes or no (plugin
/// 0.306.0+ lists "words" among its actions, issue 4965).
enum BotQuestionAnswer: Equatable {
    case approve, decline, dismiss
    case choice(String)
    case words(String)

    /// The plugin's action for it, and its body.
    var action: String {
        switch self {
        case .approve: return "approve"
        case .decline: return "decline"
        case .dismiss: return "dismiss"
        case .choice: return "answer"
        case .words: return "words"
        }
    }

    var body: [String: Any] {
        switch self {
        case .choice(let choice): return ["choice": choice]
        case .words(let text): return ["text": text]
        default: return [:]
        }
    }
}

/// What a Bot Chat did to keep its workstreams in step over the last day,
/// as the plugin's ledger has it (plugin 0.155+): what its helper model
/// flagged, what the Bot Chat sent on its own, and what it asked the user,
/// each with the lines behind it.
struct BotWorkCoordination: Equatable {
    struct Line: Equatable, Identifiable {
        let id: Int
        let ref: String
        let title: String
        /// "found", "assumes", "changed", "user" (the user's words in that
        /// workstream's chat), "ended" (a turn's report, which the watch reads
        /// too, plugin 0.220.0) or "flag".
        let kind: String
        let text: String
        let at: Date

        /// Who said it, for the line above its words.
        var saidBy: String {
            switch kind {
            case "found": return AppLocalization.string("\(ref) found", table: .bots)
            case "assumes": return AppLocalization.string("\(ref) relies on", table: .bots)
            case "changed": return AppLocalization.string("\(ref) changed", table: .bots)
            case "user": return AppLocalization.string("You told \(ref)", table: .bots)
            case "ended": return AppLocalization.string("\(ref) reported", table: .bots)
            default: return AppLocalization.string("Noticed about \(ref)", table: .bots)
            }
        }
    }

    struct Item: Equatable, Identifiable {
        enum Kind: String {
            case flag, sent, proposal
            /// What one workstream passed on to another.
            case passed
        }

        let id: String
        let kind: Kind
        let ref: String
        /// Every workstream a proposal is about (plugin 0.158.0+ asks one
        /// question for related work); just `ref` from an older plugin.
        let refs: [String]
        let title: String
        let at: Date
        let text: String
        /// A flag's other workstreams, and whether it started a turn of the
        /// Bot Chat (past the hourly limit it's only kept on the board).
        let with: [String]
        let woke: Bool
        /// A send's state: "delivered", "waiting" or "not_arrived"; empty for
        /// a passed-on finding nothing is known about yet.
        let state: String
        /// Who passed a finding on: the workstream it came from, and whether
        /// the decision model chose to, or the workstream did itself.
        let from: String
        let isByModel: Bool
        /// A proposal's: "open", "approved", "declined", "answered" (one of
        /// its choices, or the user's words) or "dismissed" (no answer), and
        /// that answer.
        private(set) var status: String
        private(set) var answer: String
        let why: [Line]
        /// An open question the user can answer on its card (plugin
        /// 0.168.0+ takes Approve and Decline for it; 0.189.0+ one of its
        /// choices).
        private(set) var canAnswer: Bool
        /// An open question the user can take off their list with no answer
        /// (plugin 0.195.0+ lists "dismiss" among its actions, issue 3105).
        private(set) var canDismiss: Bool
        /// An open question the user can answer in their own words on its
        /// card, past its choices or its yes or no, like the "Other" of
        /// Hermes' clarify (plugin 0.306.0+ lists "words", issue 4965).
        private(set) var canAnswerInOwnWords: Bool
        /// A question's options, the one the bot recommends, and whether it
        /// goes ahead with that until the user answers (plugin 0.189.0+).
        /// No choices: a yes or no.
        let choices: [String]
        let recommended: String
        let goingAhead: Bool
        /// The chat that asked when it isn't the Bot Chat (plugin 0.189.0+).
        let chat: String
        /// A question with no choices that isn't a yes or no: a clarify kept
        /// after it ran out, or one whose only answer is "words" (nothing to
        /// approve or decline). The user answers it in their own words, on
        /// its card when the plugin lists "words" (canAnswerInOwnWords,
        /// 0.306.0+), else in its chat.
        let answersInWords: Bool

        init?(row: [String: Any]) {
            guard let id = row["id"] as? String, !id.isEmpty,
                  let kind = Kind(rawValue: row["kind"] as? String ?? ""),
                  let at = (row["at"] as? NSNumber)?.doubleValue else { return nil }
            self.id = id
            self.kind = kind
            ref = row["ref"] as? String ?? ""
            var seen = Set<String>()
            let listed = (row["refs"] as? [String] ?? []).filter { !$0.isEmpty && seen.insert($0).inserted }
            refs = listed.isEmpty ? (ref.isEmpty ? [] : [ref]) : listed
            title = row["title"] as? String ?? ""
            self.at = Date(timeIntervalSince1970: at)
            text = row["text"] as? String ?? ""
            with = (row["with"] as? [String] ?? []).filter { !$0.isEmpty }
            woke = row["woke"] as? Bool ?? true
            state = row["state"] as? String ?? ""
            from = row["from"] as? String ?? ""
            isByModel = row["by"] as? String == "model"
            status = row["status"] as? String ?? ""
            answer = row["answer"] as? String ?? ""
            let actions = row["actions"] as? [String] ?? []
            var seenChoices = Set<String>()
            choices = (row["choices"] as? [String] ?? []).filter { !$0.isEmpty && seenChoices.insert($0).inserted }
            let recommended = row["recommended"] as? String ?? ""
            self.recommended = choices.contains(recommended) ? recommended : ""
            goingAhead = row["going_ahead"] as? Bool ?? false
            chat = row["chat"] as? String ?? ""
            // A free answer, or one that takes only words (nothing to approve or
            // decline), is never a yes or no.
            answersInWords = kind == .proposal && choices.isEmpty && (actions.contains("answer")
                || (actions.contains("words") && !actions.contains("approve") && !actions.contains("decline")))
            canAnswer = kind == .proposal && status == "open" && (choices.isEmpty
                ? actions.contains("approve") && actions.contains("decline")
                : actions.contains("answer"))
            canDismiss = kind == .proposal && status == "open" && actions.contains("dismiss")
            canAnswerInOwnWords = kind == .proposal && status == "open" && actions.contains("words")
            why = (row["why"] as? [[String: Any]] ?? []).enumerated().compactMap { index, line in
                guard let text = line["text"] as? String, !text.isEmpty,
                      let at = (line["at"] as? NSNumber)?.doubleValue else { return nil }
                return Line(id: index, ref: line["ref"] as? String ?? "", title: line["title"] as? String ?? "",
                            kind: line["kind"] as? String ?? "", text: text, at: Date(timeIntervalSince1970: at))
            }
        }

        /// The question as the user's tap answered it.
        func answered(_ given: BotQuestionAnswer) -> Item {
            var copy = self
            switch given {
            case .approve: copy.status = "approved"
            case .decline: copy.status = "declined"
            case .dismiss: copy.status = "dismissed"
            case .choice(let choice), .words(let choice):
                copy.status = "answered"
                copy.answer = choice
            }
            copy.canAnswer = false
            copy.canDismiss = false
            copy.canAnswerInOwnWords = false
            return copy
        }

        func answered(approved: Bool) -> Item { answered(approved ? .approve : .decline) }

        /// What happened, in a line.
        var headline: String {
            switch kind {
            case .flag where with.isEmpty:
                return AppLocalization.string("Noticed about \(ref)", table: .bots)
            case .flag:
                return AppLocalization.string("\(ref) may affect \(with.joined(separator: ", "))", table: .bots)
            case .sent:
                return AppLocalization.string("Sent to \(ref)", table: .bots)
            case .passed where from.isEmpty:
                return AppLocalization.string("Sent to \(ref)", table: .bots)
            case .passed:
                return AppLocalization.string("Passed from \(from) to \(ref)", table: .bots)
            case .proposal:
                let about = refs.joined(separator: ", ")
                return about.isEmpty ? AppLocalization.string("Asked you", table: .bots) : AppLocalization.string("Asked you about \(about)", table: .bots)
            }
        }

        /// How far it got, or nil when there's nothing to add.
        var stateText: String? {
            switch kind {
            case .flag:
                return woke ? nil : AppLocalization.string("Kept on the board", table: .bots)
            case .sent, .passed:
                switch state {
                case "" where kind == .passed: return nil
                case "delivered": return AppLocalization.string("In its chat", table: .bots)
                case "not_arrived": return AppLocalization.string("Didn’t arrive", table: .bots)
                default: return AppLocalization.string("Not in its chat yet", table: .bots)
                }
            case .proposal:
                switch status {
                case "approved": return AppLocalization.string("You approved", table: .bots)
                case "declined": return AppLocalization.string("You declined")
                case "dismissed": return AppLocalization.string("You dismissed it", table: .bots)
                case "answered":
                    // Not one of its choices: the user's own words (issue 4965), or a kept clarify's.
                    return choices.contains(answer)
                        ? AppLocalization.string("You picked “\(answer)”", table: .bots)
                        : AppLocalization.string("You answered “\(answer)”", table: .bots)
                default:
                    if goingAhead {
                        return recommended.isEmpty
                            ? AppLocalization.string("Going ahead unless you say no", table: .bots)
                            : AppLocalization.string("Going ahead with “\(recommended)” unless you pick another", table: .bots)
                    }
                    return AppLocalization.string("No answer yet", table: .bots)
                }
            }
        }

        /// What the lines behind it are, said above them.
        func whyCaption(botName: String) -> String? {
            switch kind {
            case .flag: return AppLocalization.string("What a helper model read while the work ran.", table: .bots)
            case .sent: return AppLocalization.string("What was on \(botName)’s board in the half hour before.", table: .bots)
            case .proposal, .passed: return nil
            }
        }

        /// Who chose to pass a finding on; nil for anything else.
        var passedBy: String? {
            guard kind == .passed else { return nil }
            if isByModel { return AppLocalization.string("The decision model chose to pass this on.", table: .bots) }
            return from.isEmpty ? nil : AppLocalization.string("\(from) passed this on itself.", table: .bots)
        }
    }

    /// "ask" or "auto"; "off" lists nothing.
    let mode: String
    private(set) var items: [Item]

    /// What the bot asked the user and still waits on, oldest first: the
    /// Work panel shows them above the work, each answered on its card, or,
    /// one to answer in words, in its chat. Dismiss is drawn only beside an
    /// answer: the plugin (0.195.0+) offers "dismiss" only alongside "answer"
    /// or an answer in words, so a dismiss-only question never comes, and
    /// listing one would draw answer buttons Hermes refuses (issue 3131).
    /// NeedsYouItem.init?(question:) filters the same way.
    var openQuestions: [Item] {
        items.filter { $0.canAnswer || $0.canAnswerInOwnWords || ($0.answersInWords && $0.status == "open") }
            .sorted { $0.at < $1.at }
    }

    /// The list with one question as the user's tap answered it.
    func answering(_ id: String, with given: BotQuestionAnswer) -> BotWorkCoordination {
        var copy = self
        copy.items = items.map { $0.id == id ? $0.answered(given) : $0 }
        return copy
    }

    func answering(_ id: String, approved: Bool) -> BotWorkCoordination {
        answering(id, with: approved ? .approve : .decline)
    }

    init?(_ response: [String: Any]?) {
        guard let response, let mode = response["mode"] as? String else { return nil }
        self.mode = mode
        items = (response["items"] as? [[String: Any]] ?? []).compactMap(Item.init(row:))
    }
}

/// How much more a bot can take on, by the count its plugin starts a
/// workstream by (plugin 0.350.0+, Eric 2026-12-26).
struct BotWorkCapacity: Equatable {
    let limit: Int
    let held: Int
    /// How many more it could start now.
    let freeCount: Int
    /// Those whose records the plugin can't read, counted as in use.
    let unclearCount: Int

    /// Nil for a count that's missing or doesn't add up: a place is never
    /// called free on a guess.
    init?(_ row: [String: Any]?) {
        guard let row, let limit = Self.count(row["limit"]), let held = Self.count(row["held"]), let free = Self.count(row["free"]),
              let waiting = Self.count(row["waiting"]), let unclear = Self.count(row["unclear"]),
              free == max(0, limit - held),
              waiting <= held, unclear <= held - waiting else { return nil }
        self.limit = limit
        self.held = held
        freeCount = free
        unclearCount = unclear
    }

    /// A whole number from none up, as JSON says one: never a boolean, a
    /// fraction or text.
    /// Nor one no bot could have: the counts are added up as the user taps,
    /// and a sum past `Int` ends the app.
    static func count(_ value: Any?) -> Int? {
        guard let count = BotWorkSettings.WatchBudget.integer(value), (0...mostCounted).contains(count) else { return nil }
        return count
    }

    static let mostCounted = 1_000_000

    /// "5 free", with any the plugin couldn't read. The limit itself stays
    /// in Edit Bot (Eric, 2026-11-01).
    var text: String {
        var parts = [AppLocalization.string("\(freeCount) free", table: .bots)]
        if unclearCount > 0 { parts.append(AppLocalization.string("\(unclearCount) unclear", table: .bots)) }
        return parts.joined(separator: " · ")
    }
}

/// One bot's work as the plugin last listed it.
struct BotWorkSnapshot: Equatable {
    /// The bot's profile the list was read for.
    let profile: String
    /// "off" while the bot's workstreams are off; "strict", "lookups" or "open".
    let policy: String
    let botName: String
    var items: [BotWorkItem]
    /// Those in a turn now, a call's jobs too. A plugin before 0.350.0
    /// counts the ones that only wait in.
    private(set) var workingCount: Int
    /// Nil from a plugin that doesn't say, and once the read it came from
    /// may no longer hold (`forgetFree`).
    private(set) var capacity: BotWorkCapacity?
    /// Those that wait on something that starts them again by itself (a
    /// background job, an answer, their agents); 0 where `tellsWaits` is off.
    private(set) var waitingCount: Int
    /// Whether the plugin tells them from the ones that work.
    let tellsWaits: Bool
    /// What waits on the user: workstreams that need them, and the
    /// questions the Bot Chat asked and waits on (`questionCount`).
    private(set) var needsYouCount: Int
    /// Open questions the user can answer on their cards (plugin 0.168.0+
    /// counts them); they're part of `needsYouCount`.
    private(set) var questionCount: Int
    private(set) var readyCount: Int
    /// Background processes the Bot Chat and its open workstreams started
    /// that still run (plugin 0.248.0+; 0 before), by the chat that started
    /// each (issue 4125).
    let backgroundCount: Int
    private(set) var resolvedCount: Int
    /// Every workstream's chat the plugin knows, resolved ones too.
    let knownSessionIDs: Set<String>
    /// What the plugin named that list with (`workstream_sessions_rev`), so
    /// the next read asks for it only if it changed (notifier issue 1732);
    /// nil from a plugin before it.
    let sessionsRevision: String?
    /// Who drives the bot's screen now and who used it last; nil from a
    /// plugin before Bot Screen.
    let screen: BotScreenUse?
    /// What the Bot Chat did to keep the work in step; nil from a plugin
    /// before the list (0.155).
    private(set) var coordination: BotWorkCoordination?
    /// How many background agents the Bot Chat itself started that still
    /// run (a Bot Chat on Everything Here, or with its workstreams off,
    /// delegates itself); 0 from a plugin before the count (app issue 2206).
    let botChatAgentCount: Int
    /// Shown from the phone's copy of an earlier read while the plugin is
    /// asked again: its counts may be old, so the read that follows isn't
    /// news (no finish ripple for what came back before it).
    var isKept = false

    init?(response: [String: Any], profile: String) {
        guard response["ok"] as? Bool == true, let rows = response["work"] as? [[String: Any]] else { return nil }
        self.profile = profile
        policy = response["policy"] as? String ?? "off"
        botName = response["bot"] as? String ?? profile
        items = rows.compactMap(BotWorkItem.init(row:))
        let counts = response["counts"] as? [String: Any] ?? [:]
        let atWork = BotWorkCapacity.count(counts["at_work"])
        tellsWaits = atWork != nil
        workingCount = atWork ?? BotWorkCapacity.count(counts["working"]) ?? 0
        capacity = BotWorkCapacity(response["capacity"] as? [String: Any])
        // Apart from the free count, which may not add up: a wait is still one.
        // The plugin's number unless it says more wait than hold a place; then the rows that say so.
        let row = response["capacity"] as? [String: Any]
        let held = BotWorkCapacity.count(row?["held"]) ?? .max
        if !tellsWaits {
            waitingCount = 0
        } else if let waits = BotWorkCapacity.count(row?["waiting"]), waits <= held {
            waitingCount = waits
        } else {
            waitingCount = items.filter { !$0.isClosed && $0.isHeldUp }.count
        }
        questionCount = BotWorkCapacity.count(counts["questions"]) ?? 0
        needsYouCount = (BotWorkCapacity.count(counts["needs_you"]) ?? 0) + questionCount
        readyCount = BotWorkCapacity.count(counts["ready"]) ?? 0
        backgroundCount = BotWorkCapacity.count(counts["background"]) ?? 0
        resolvedCount = BotWorkCapacity.count(response["resolved_count"]) ?? 0
        knownSessionIDs = Set((response["workstream_sessions"] as? [String] ?? []).filter { !$0.isEmpty })
        sessionsRevision = (response["workstream_sessions_rev"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        screen = BotScreenUse(response["screen"] as? [String: Any])
        coordination = BotWorkCoordination(response["coordination"] as? [String: Any])
        botChatAgentCount = BotWorkCapacity.count(response["bot_chat_agents"]) ?? 0
    }

    var isOn: Bool { policy != "off" }

    /// Its work changes by itself: it's worth reading again soon.
    var goesOn: Bool { workingCount > 0 || waitingCount > 0 || items.contains { $0.status == "starting" } }

    /// What it can still take on, to show: never from an earlier read, nor
    /// with its workstreams off.
    var freeText: String? { isOn && !isKept ? capacity?.text : nil }

    /// How many are free is only as good as the read that said it: after a
    /// read that failed or a tap that may have changed it, nothing says so
    /// until the plugin answers again.
    mutating func forgetFree() { capacity = nil }

    /// The list with one row as an action left it, its counts moved by the
    /// row's change, as the plugin counts them, so the strip follows a Stop
    /// at once.
    func replacing(_ item: BotWorkItem) -> BotWorkSnapshot {
        guard let index = items.firstIndex(where: { $0.ref == item.ref }) else { return self }
        var copy = self
        let old = items[index]
        if item.isClosed {
            // Resolved: it leaves the list for the Resolved one.
            copy.items.remove(at: index)
            copy.resolvedCount += old.isClosed ? 0 : 1
            copy.add(old, sign: -1)
            return copy
        }
        copy.items[index] = item
        copy.workingCount = max(0, workingCount - counts(old, "working") + counts(item, "working"))
        copy.waitingCount = max(0, waitingCount - counts(old, "waiting") + counts(item, "waiting"))
        copy.needsYouCount = max(0, needsYouCount - counts(old, "needs_you") + counts(item, "needs_you"))
        copy.readyCount = max(0, readyCount - counts(old, "ready") + counts(item, "ready"))
        return copy
    }

    /// The list with a question as the user's tap answered it: it stops
    /// waiting on them at once, as the plugin counts it.
    func answering(_ id: String, approved: Bool) -> BotWorkSnapshot {
        answering(id, with: approved ? .approve : .decline)
    }

    func answering(_ id: String, with given: BotQuestionAnswer) -> BotWorkSnapshot {
        // Dismiss and words also take one answered in words, which has no buttons.
        guard let coordination, coordination.items.contains(where: { item in
            guard item.id == id else { return false }
            switch given {
            case .dismiss: return item.canDismiss
            case .words: return item.canAnswerInOwnWords
            default: return item.canAnswer
            }
        }) else { return self }
        var copy = self
        copy.coordination = coordination.answering(id, with: given)
        if questionCount > 0 {
            copy.questionCount = questionCount - 1
            copy.needsYouCount = max(0, needsYouCount - 1)
        }
        return copy
    }

    /// The list with a row the user reopened from the Resolved list back
    /// at its top.
    func reopening(_ item: BotWorkItem) -> BotWorkSnapshot {
        guard !item.isClosed, !items.contains(where: { $0.ref == item.ref }) else { return replacing(item) }
        var copy = self
        copy.items.insert(item, at: 0)
        copy.resolvedCount = max(0, resolvedCount - 1)
        copy.add(item, sign: 1)
        return copy
    }

    private mutating func add(_ item: BotWorkItem, sign: Int) {
        workingCount = max(0, workingCount + sign * counts(item, "working"))
        waitingCount = max(0, waitingCount + sign * counts(item, "waiting"))
        needsYouCount = max(0, needsYouCount + sign * counts(item, "needs_you"))
        readyCount = max(0, readyCount + sign * counts(item, "ready"))
    }

    private func counts(_ item: BotWorkItem, _ count: String) -> Int {
        guard item.kind == .workstream, !item.isClosed else { return 0 }
        switch count {
        case "working": return ["starting", "running"].contains(item.status) && !(tellsWaits && item.isHeldUp) ? 1 : 0
        case "waiting": return tellsWaits && item.isHeldUp ? 1 : 0
        case "needs_you": return item.needsYou ? 1 : 0
        default: return item.status == "ready" && !item.needsYou ? 1 : 0
        }
    }

    /// The panel's sections: what the user pinned, then work still at it
    /// or waiting on them, then the rest, newest change first.
    var pinned: [BotWorkItem] { items.filter(\.isPinned) }
    /// What waits on the user comes first, each group in the list's order.
    var active: [BotWorkItem] {
        let shown = items.filter { $0.isActive && !$0.isPinned }
        return shown.filter(\.needsYou) + shown.filter { !$0.needsYou }
    }
    var recent: [BotWorkItem] { items.filter { !$0.isActive && !$0.isPinned } }

    /// Every workstream's chat, so lists and search leave them to the bot.
    /// Not a call's job's: it stays listed under Voice Jobs.
    var sessionIDs: Set<String> {
        Set(items.compactMap { $0.kind == .workstream && $0.fromCall.isEmpty && !$0.sessionID.isEmpty ? $0.sessionID : nil })
            .union(knownSessionIDs)
    }

    /// The workstream a chat is. A call's job isn't one: its chat stays a
    /// Voice Jobs chat, with its own title, Back and Stop.
    func item(forSession ids: Set<String>) -> BotWorkItem? {
        items.first { $0.kind == .workstream && $0.fromCall.isEmpty && ids.contains($0.sessionID) }
    }

    /// The words under the Bot Chat's title ("1 working · 6 waiting ·
    /// 5 free"), or nil when there's no work to show.
    var stripText: String? {
        var parts: [String] = []
        if workingCount > 0 { parts.append(AppLocalization.string("\(workingCount) working", table: .bots)) }
        if waitingCount > 0 { parts.append(AppLocalization.string("\(waitingCount) waiting", table: .bots)) }
        if needsYouCount > 0 { parts.append(AppLocalization.string("\(needsYouCount) needs you", table: .bots)) }
        if readyCount > 0 { parts.append(AppLocalization.string("\(readyCount) ready", table: .bots)) }
        // Resolved work alone still opens the panel, for its Resolved list,
        // and so do processes running with no workstream (issue 4125).
        // One whose records can't be read isn't listed, only counted.
        if parts.isEmpty, !items.isEmpty || resolvedCount > 0 || backgroundCount > 0 || (freeText != nil && (capacity?.unclearCount ?? 0) > 0) { return AppLocalization.string("Work (workstreams)", table: .bots) }
        if !parts.isEmpty, let freeText { parts.append(freeText) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The Work panel's reads and the user's actions, through the host's
/// notifier plugin. A bot's work is driven in the dashboard's own process,
/// so a plugin that serves `dashboard-profiles` is asked with
/// `?conduit_profile=` (Hermes would send a `?profile=` route for a
/// secondary bot to a plugin host without the session API).
final class BotWorkstreamsClient {
    static let capability = "bot-workstreams"
    /// The plugin keeps a voice call's jobs too (`POST /workstreams/adopt`).
    static let adoptCapability = "work-adopt"
    static let callEndedCapability = "work-call-ended"
    static let path = "/api/plugins/conduit_push/workstreams"

    typealias Request = WorkspaceFilesClient.Request

    enum Failure: Error {
        case malformed
        /// The answer left out a list of workstream chats the phone doesn't hold.
        case unheldSessions
    }

    private let profile: String
    private let parameter: String
    private let request: Request

    init(profile: String, parameter: String, request: @escaping Request) {
        self.profile = profile
        self.parameter = parameter
        self.request = request
    }

    /// Where the list is kept on the phone, per dashboard and profile.
    static let keptRoute = path

    /// `held`: the bot's work as last read, whose list of workstream chats
    /// the plugin leaves out while it's unchanged (notifier issue 1732: it
    /// names every workstream ever started, and the panel reads often).
    @MainActor
    func list(keptIn answers: KeptAnswers? = nil, holding held: BotWorkSnapshot? = nil) async throws -> BotWorkSnapshot {
        let botProfile = profile
        let asking = DashboardPath.withProfile(Self.route(holding: held?.sessionsRevision), profile: botProfile, parameter: parameter)
        let plain = DashboardPath.withProfile(Self.path, profile: botProfile, parameter: parameter)
        let read = { () async throws -> [String: Any] in
            let response: [String: Any]
            do {
                response = try Self.filling(try await self.request(asking, "GET", nil), from: held)
            } catch Failure.unheldSessions where asking != plain {
                // Left out a list the phone doesn't hold: asked again plainly, once.
                response = try Self.filling(try await self.request(plain, "GET", nil), from: nil)
            }
            guard BotWorkSnapshot(response: response, profile: botProfile) != nil else { throw Failure.malformed }
            return response
        }
        let response: [String: Any]
        if let answers {
            response = try await answers.keep(Self.keptRoute, false, read)
        } else {
            response = try await read()
        }
        guard let snapshot = BotWorkSnapshot(response: response, profile: botProfile) else { throw Failure.malformed }
        return snapshot
    }

    /// The list's route, asking the plugin to leave out the workstream chats
    /// it named `revision` while they're still those.
    static func route(holding revision: String?) -> String {
        guard let revision, let encoded = DashboardPath.encodedQueryComponent(revision) else { return path }
        return "\(path)?sessions_rev=\(encoded)"
    }

    /// The answer with the workstream chats `held` lists put back where the
    /// plugin left them out as unchanged, so what's kept and shown is whole.
    /// An answer that leaves out a list the phone doesn't hold, under any
    /// revision or an empty one, is refused (`unheldSessions`): with no list
    /// its workstreams would show in the chat lists.
    static func filling(_ response: [String: Any], from held: BotWorkSnapshot?) throws -> [String: Any] {
        guard response["ok"] as? Bool == true, response["workstream_sessions"] == nil,
              response["workstream_sessions_rev"] != nil else { return response }
        guard let revision = response["workstream_sessions_rev"] as? String, !revision.isEmpty,
              let held, held.sessionsRevision == revision else { throw Failure.unheldSessions }
        var whole = response
        whole["workstream_sessions"] = held.knownSessionIDs.sorted()
        return whole
    }

    /// A page of the bot's resolved work, last resolved first, and whether
    /// there's another (`before`: the last row's resolved time).
    @MainActor
    func resolved(before: Date? = nil) async throws -> (items: [BotWorkItem], more: Bool) {
        var route = "\(Self.path)?resolved=1"
        if let before { route += "&before=\(before.timeIntervalSince1970)" }
        let response = try await request(DashboardPath.withProfile(route, profile: profile, parameter: parameter), "GET", nil)
        guard response["ok"] as? Bool == true, let rows = response["work"] as? [[String: Any]] else { throw Failure.malformed }
        return (rows.compactMap(BotWorkItem.init(row:)), response["more"] as? Bool ?? false)
    }

    /// The list kept for the bot, or nil.
    @MainActor
    func kept(in answers: KeptAnswers) -> BotWorkSnapshot? {
        answers.kept(Self.keptRoute).flatMap { BotWorkSnapshot(response: $0, profile: profile) }
    }

    /// Keeps a voice call's job in the bot's registry (M5), once Hermes takes
    /// the job's request: the Work panel lists it as a call's. `via`
    /// is "phone" or "watch". The row, or nil when the plugin kept none.
    @MainActor
    func adopt(sessionID: String, title: String, via: String, goal: String, chat: String? = nil,
               result: String? = nil, call: String? = nil) async throws -> BotWorkItem? {
        let path = DashboardPath.withProfile("\(Self.path)/adopt", profile: profile, parameter: parameter)
        var body: [String: Any] = ["session_id": sessionID, "title": title, "via": via,
                                   "goal": String(goal.prefix(2_000))]
        // The chat the call is kept with: the Bot Chat's makes it the coordinator's own.
        if let chat, !chat.isEmpty { body["chat"] = chat }
        // A turn that ended before it was kept: the row settles with its reply.
        if let result { body["result"] = String(result.prefix(8_000)) }
        // The call's own id: its end releases only its own hold.
        if let call, !call.isEmpty { body["call"] = call }
        let response = try await request(path, "POST", body)
        guard response["ok"] as? Bool == true else { throw Failure.malformed }
        return (response["work"] as? [String: Any]).flatMap(BotWorkItem.init(row:))
    }

    /// A call kept with `chat` ended: a Bot Chat's held updates go out.
    func callEnded(chat: String, call: String? = nil) async throws {
        let path = DashboardPath.withProfile("\(Self.path)/call-ended", profile: profile, parameter: parameter)
        var body: [String: Any] = ["chat": chat]
        if let call, !call.isEmpty { body["call"] = call }
        let response = try await request(path, "POST", body)
        guard response["ok"] as? Bool == true else { throw Failure.malformed }
    }

    /// The user's action on a workstream; the row as it is now.
    @MainActor
    func act(ref: String, action: BotWorkItem.Action, text: String? = nil,
             requestID: String? = nil, noticeID: String? = nil) async throws -> BotWorkItem? {
        guard let encoded = DashboardPath.encodedQueryComponent(ref) else { throw Failure.malformed }
        let path = DashboardPath.withProfile("\(Self.path)/\(encoded)/\(action.rawValue)", profile: profile, parameter: parameter)
        var body: [String: Any] = [:]
        if let text { body["text"] = text }
        if let requestID { body["request_id"] = requestID }
        if let noticeID { body["notification_id"] = noticeID }
        let response = try await request(path, "POST", body)
        guard response["ok"] as? Bool == true else { throw Failure.malformed }
        return (response["work"] as? [String: Any]).flatMap(BotWorkItem.init(row:))
    }

    /// The user's own answer to a question the Bot Chat asked them (`id`:
    /// P1), tapped on its card: the plugin keeps it, and on a yes tells the
    /// Bot Chat, which goes ahead.
    @MainActor
    func answer(question id: String, approved: Bool) async throws {
        try await answer(question: id, with: approved ? .approve : .decline)
    }

    /// The same with one of the question's choices (plugin 0.189.0+): the
    /// plugin tells the chat that asked, the Bot Chat or another.
    @MainActor
    func answer(question id: String, with given: BotQuestionAnswer) async throws {
        guard let encoded = DashboardPath.encodedQueryComponent(id) else { throw Failure.malformed }
        let path = DashboardPath.withProfile("\(Self.path)/\(encoded)/\(given.action)",
                                             profile: profile, parameter: parameter)
        let response = try await request(path, "POST", given.body)
        guard response["ok"] as? Bool == true else { throw Failure.malformed }
    }
}

/// A bot's work settings as Edit Bot > Work shows them: whether its Bot
/// Chat coordinates work at all, what it may do itself, how many
/// workstreams run at once, what a restart does, and what its workstreams
/// ask approval for. Kept by the plugin, so every device shows the same.
struct BotWorkSettings: Equatable {
    /// What the Bot Chat does itself (notifier issue 619, Eric 2026-11-08):
    /// strict only coordinates; lookups ("Quick Things Here") does quick
    /// things, any tool for a few steps of a turn; open ("Everything Here")
    /// does everything. Under each, what shows or asks the user stays in the
    /// Bot Chat.
    enum Policy: String, CaseIterable {
        case off, strict, lookups, open
    }

    enum AfterRestart: String, CaseIterable {
        case `continue`, ask
    }

    enum Approvals: String, CaseIterable {
        /// As the bot's chats ask, by its approval mode in Hermes.
        case chats
        /// The user's own go-ahead before a step that can't be undone.
        case ask
        /// Nothing asked: Hermes' approvals are off in each workstream.
        case off
    }

    /// How independently the Bot Chat keeps its workstreams working together
    /// in the turns it starts itself, a work update's (Eric 2026-11-10): it
    /// asks before it starts, stops or redirects work, does those on its
    /// own, or only passes reports on.
    enum Coordination: String, CaseIterable {
        case off, ask, auto
    }

    var policy: Policy
    /// The settings this plugin takes: one from before Everything Here
    /// doesn't list them, and takes off, strict and lookups.
    var policies: [Policy]
    var maxRunning: Int
    var maxRunningLimit: Int
    var afterRestart: AfterRestart
    var approvals: Approvals
    /// The bot's approval mode in Hermes ("manual", "smart" or "off").
    var chatApprovals: String
    /// The model new workstreams start on; nil for the bot's own, the one
    /// its Bot Chat uses (Eric 2026-11-03).
    var workstreamModel: Model?
    /// nil on a plugin from before Coordination, which shows no such choice.
    var coordination: Coordination?
    /// How many steps a Quick Things Here turn does in the Bot Chat before
    /// the rest goes to a workstream (Eric 2026-11-10); nil on a plugin
    /// that doesn't take it, which holds it at 5 and shows no such choice.
    var quickSteps: Int?
    /// The step counts this plugin takes.
    var quickStepsChoices: [Int]
    /// Why workstreams can't run on this Hermes, as the plugin says it.
    var unavailable: String?
    /// The watch's rolling-hour limits: helper model reads and Bot Chat
    /// wakeups. Nil on a plugin without them, or a malformed pair, which
    /// shows no budget controls and never sends a watch_budget change.
    var watchBudget: WatchBudget?
    static let autoSendLimits = [4, 8, 16, 32]
    var autoSendLimit: Int?
    /// The model that decides which workstreams should hear about a finding;
    /// nil on a plugin that takes none, which keeps the Watch Model row.
    var decision: DecisionModel?
    /// Whether the bot runs the new way of working; nil on a plugin without
    /// the choice, which shows no switch.
    var managedWork: Bool?

    var usesManagedWork: Bool {
        get { managedWork ?? false }
        set { if managedWork != nil { managedWork = newValue } }
    }

    /// Whether that model passes findings on, for the switch.
    var passesOnFindings: Bool {
        get { decision?.isOn ?? false }
        set { decision?.isOn = newValue }
    }

    /// The decision model as the host keeps it. Its key never comes back.
    struct DecisionModel: Equatable {
        /// Which request the model's endpoint takes: Jev's, OpenAI's
        /// Decisions, or an ordinary chat.
        enum Format: String {
            case systemone, decisions, chat
        }

        var isOn: Bool
        var provider = ""
        var model = ""
        /// Set when it was entered by hand.
        var endpoint = ""
        var format: Format?
        var hasKey = false
        /// Nothing picked, so Hermes chooses the helper, as before there was
        /// a choice. False on a host that then has none.
        var isAutomatic = false

        init(isOn: Bool, provider: String = "", model: String = "", endpoint: String = "", format: Format? = nil, hasKey: Bool = false) {
            self.isOn = isOn
            self.provider = provider
            self.model = model
            self.endpoint = endpoint
            self.format = format
            self.hasKey = hasKey
        }

        /// Nil unless the host sent both the switch and the model.
        init?(response: [String: Any]) {
            guard let route = response["impact_route"] as? String, route == "on" || route == "off",
                  let row = response["decision_model"] as? [String: Any] else { return nil }
            isOn = route == "on"
            let provider = row["provider"] as? String ?? ""
            let model = row["model"] as? String ?? ""
            guard !model.isEmpty, !provider.isEmpty, provider != "auto" else {
                isAutomatic = row["automatic"] as? Bool ?? false
                return
            }
            self.provider = provider
            self.model = model
            endpoint = row["endpoint"] as? String ?? ""
            format = (row["format"] as? String).flatMap(Format.init(rawValue:))
            hasKey = row["has_key"] as? Bool ?? false
        }
    }

    /// The watch's hourly budget for coordination, as the plugin keeps it:
    /// helper model reads and Bot Chat wakeups in a rolling hour.
    struct WatchBudget: Equatable {
        enum Preset: String, CaseIterable {
            case economy, standard, high, custom
        }

        static let readsRange = 1...240
        static let wakeupsRange = 1...120
        static let economy = WatchBudget(uncheckedReads: 10, uncheckedWakeups: 4)
        static let standard = WatchBudget(uncheckedReads: 30, uncheckedWakeups: 12)
        static let high = WatchBudget(uncheckedReads: 120, uncheckedWakeups: 48)

        let reads: Int
        let wakeups: Int

        private init(uncheckedReads: Int, uncheckedWakeups: Int) {
            reads = uncheckedReads
            wakeups = uncheckedWakeups
        }

        init?(reads: Int, wakeups: Int) {
            guard Self.readsRange.contains(reads), Self.wakeupsRange.contains(wakeups) else { return nil }
            self.init(uncheckedReads: reads, uncheckedWakeups: wakeups)
        }

        init?(_ object: Any?) {
            guard let object = object as? [String: Any],
                  let reads = Self.integer(object["reads"]),
                  let wakeups = Self.integer(object["wakeups"]),
                  let budget = WatchBudget(reads: reads, wakeups: wakeups) else { return nil }
            self = budget
        }

        /// A JSON integer only: never a boolean, fraction or text.
        static func integer(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, !AnyCodable.isBoolean(number) else { return nil }
            let double = number.doubleValue
            guard double.isFinite, double == double.rounded(.towardZero) else { return nil }
            return Int(exactly: double)
        }

        var preset: Preset {
            if self == .economy { return .economy }
            if self == .standard { return .standard }
            if self == .high { return .high }
            return .custom
        }

        static func budget(for preset: Preset) -> WatchBudget? {
            switch preset {
            case .economy: return .economy
            case .standard: return .standard
            case .high: return .high
            case .custom: return nil
            }
        }

        var body: [String: Any] {
            ["reads": reads, "wakeups": wakeups]
        }
    }

    /// A model Hermes' `session.create` takes, as the plugin keeps it. An
    /// empty model with a reasoning level runs the Bot Chat's model at that
    /// level (Same as Bot Chat with a level of its own).
    struct Model: Equatable {
        var model: String
        var provider: String = ""
        var reasoningEffort: String = ""

        init(model: String, provider: String = "", reasoningEffort: String = "") {
            self.model = model
            self.provider = provider
            self.reasoningEffort = reasoningEffort
        }

        init?(_ object: Any?) {
            guard let object = object as? [String: Any] else { return nil }
            let model = (object["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let effort = (object["reasoning_effort"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !model.isEmpty || !effort.isEmpty else { return nil }
            self.init(model: model, provider: model.isEmpty ? "" : object["provider"] as? String ?? "",
                      reasoningEffort: effort)
        }

        /// No model of its own: the Bot Chat's, at `reasoningEffort`.
        var followsBotChat: Bool { model.isEmpty }

        var body: [String: Any] {
            var body: [String: Any] = [:]
            if !model.isEmpty { body["model"] = model }
            if !model.isEmpty, !provider.isEmpty { body["provider"] = provider }
            if !reasoningEffort.isEmpty { body["reasoning_effort"] = reasoningEffort }
            return body
        }
    }

    /// What a plugin from before Everything Here takes.
    static let olderPolicies: [Policy] = [.off, .strict, .lookups]

    var isOn: Bool { policy != .off }

    /// Edit Bot > Work's Coordinate Work toggle: turning it on comes back
    /// with lookups, the plugin's default (Eric 2026-11-03); a policy
    /// already on stays as it is.
    var isOnSetting: Bool {
        get { isOn }
        set { policy = newValue ? (policy == .off ? .lookups : policy) : .off }
    }

    init(policy: Policy = .lookups, policies: [Policy] = Self.olderPolicies, maxRunning: Int = 4, maxRunningLimit: Int = 6,
         afterRestart: AfterRestart = .continue, approvals: Approvals = .chats,
         chatApprovals: String = "manual", workstreamModel: Model? = nil, coordination: Coordination? = nil,
         quickSteps: Int? = nil, quickStepsChoices: [Int] = [], unavailable: String? = nil,
         watchBudget: WatchBudget? = nil, autoSendLimit: Int? = nil,
         decision: DecisionModel? = nil, managedWork: Bool? = nil) {
        self.policy = policy
        self.policies = policies
        self.maxRunning = maxRunning
        self.maxRunningLimit = maxRunningLimit
        self.afterRestart = afterRestart
        self.approvals = approvals
        self.chatApprovals = chatApprovals
        self.workstreamModel = workstreamModel
        self.coordination = coordination
        self.quickSteps = quickSteps
        self.quickStepsChoices = quickStepsChoices
        self.unavailable = unavailable
        self.watchBudget = watchBudget
        self.autoSendLimit = autoSendLimit
        self.decision = decision
        self.managedWork = managedWork
    }

    init?(response: [String: Any]) {
        guard response["ok"] as? Bool == true,
              let policy = (response["policy"] as? String).flatMap(Policy.init(rawValue:)),
              let maxRunning = response["max_running"] as? Int else { return nil }
        let limit = max(response["max_running_limit"] as? Int ?? maxRunning, 1)
        let managedWork: Bool? = switch response["managed_work"] as? String {
        case "on": true
        case "off": false
        default: nil
        }
        let listed = (response["policies"] as? [String])?.compactMap(Policy.init(rawValue:))
        self.init(
            policy: policy,
            policies: listed.map { $0.isEmpty ? Self.olderPolicies : $0 } ?? Self.olderPolicies,
            maxRunning: min(max(maxRunning, 1), limit),
            maxRunningLimit: limit,
            afterRestart: (response["after_restart"] as? String).flatMap(AfterRestart.init(rawValue:)) ?? .continue,
            approvals: (response["workstream_approvals"] as? String).flatMap(Approvals.init(rawValue:)) ?? .chats,
            chatApprovals: (response["chat_approvals"] as? String) ?? "manual",
            workstreamModel: Model(response["workstream_model"]),
            coordination: (response["coordination"] as? String).flatMap(Coordination.init(rawValue:)),
            quickSteps: (response["quick_steps"] as? Int).flatMap { $0 > 0 ? $0 : nil },
            quickStepsChoices: (response["quick_steps_choices"] as? [Int]) ?? [],
            unavailable: (response["unavailable"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            watchBudget: WatchBudget(response["watch_budget"]),
            autoSendLimit: WatchBudget.integer(response["auto_send_limit"]).flatMap {
                Self.autoSendLimits.contains($0) ? $0 : nil
            },
            decision: DecisionModel(response: response),
            managedWork: managedWork
        )
    }

    /// The plugin's body for what differs from `old`; empty when nothing does.
    func change(from old: BotWorkSettings) -> [String: Any] {
        var body: [String: Any] = [:]
        if policy != old.policy { body["policy"] = policy.rawValue }
        if maxRunning != old.maxRunning { body["max_running"] = maxRunning }
        if afterRestart != old.afterRestart { body["after_restart"] = afterRestart.rawValue }
        if approvals != old.approvals { body["workstream_approvals"] = approvals.rawValue }
        if coordination != old.coordination, let coordination { body["coordination"] = coordination.rawValue }
        if quickSteps != old.quickSteps, let quickSteps { body["quick_steps"] = quickSteps }
        // Only a deliberate budget change on a host that showed a budget
        // sends it, and always as the full validated pair.
        if let autoSendLimit, let previous = old.autoSendLimit, previous != autoSendLimit,
           Self.autoSendLimits.contains(autoSendLimit) {
            body["auto_send_limit"] = autoSendLimit
        }
        if let watchBudget, let oldBudget = old.watchBudget, watchBudget != oldBudget {
            body["watch_budget"] = watchBudget.body
        }
        // Only the switch is the plugin's: the model is saved to Hermes'
        // helper slot.
        if let decision, let oldDecision = old.decision, decision.isOn != oldDecision.isOn {
            body["impact_route"] = decision.isOn ? "on" : "off"
        }
        if let managedWork, let was = old.managedWork, managedWork != was {
            body["managed_work"] = managedWork ? "on" : "off"
        }
        if workstreamModel != old.workstreamModel {
            // null: back to the bot's own.
            body["workstream_model"] = workstreamModel.map { $0.body as Any } ?? NSNull()
        }
        return body
    }

    func confirmsAutoSendLimit(_ saved: BotWorkSettings, from old: BotWorkSettings) -> Bool {
        old.autoSendLimit == autoSendLimit || (autoSendLimit != nil && saved.autoSendLimit == autoSendLimit)
    }

    /// Verify only a deliberate edit. An unrelated save can legitimately
    /// return a newer budget set from another device.
    func confirmsWatchBudget(_ saved: BotWorkSettings, from old: BotWorkSettings) -> Bool {
        guard old.watchBudget != nil, old.watchBudget != watchBudget else { return true }
        guard let watchBudget else { return false }
        return saved.watchBudget == watchBudget
    }
}

/// Edit Bot > Work's reads and saves, through the host's notifier plugin,
/// named like the Work panel's (`?conduit_profile=`).
final class BotWorkSettingsClient {
    static let capability = "bot-work-settings"
    static let path = "/api/plugins/conduit_push/workstreams/settings"

    private let profile: String
    private let parameter: String
    private let request: BotWorkstreamsClient.Request

    init(profile: String, parameter: String, request: @escaping BotWorkstreamsClient.Request) {
        self.profile = profile
        self.parameter = parameter
        self.request = request
    }

    private var route: String { DashboardPath.withProfile(Self.path, profile: profile, parameter: parameter) }

    @MainActor
    func load() async throws -> BotWorkSettings {
        guard let settings = BotWorkSettings(response: try await request(route, "GET", nil)) else {
            throw BotWorkstreamsClient.Failure.malformed
        }
        return settings
    }

    /// The Test button: the host asks the saved decision model one made-up
    /// question.
    @MainActor
    func testDecisionModel() async throws -> DecisionModelTest {
        let path = DashboardPath.withProfile(BotWorkstreamsClient.path + "/test-model", profile: profile, parameter: parameter)
        return DecisionModelTest(response: try await request(path, "POST", [:]))
    }

    /// Saves `change` (the plugin's field names); the settings as they are now.
    @MainActor
    func save(_ change: [String: Any]) async throws -> BotWorkSettings {
        guard let settings = BotWorkSettings(response: try await request(route, "POST", change)) else {
            throw BotWorkstreamsClient.Failure.malformed
        }
        return settings
    }
}

/// A Bot Chat's work tool call, as its transcript card shows it ("Started
/// W3: Login bug", "Asked Nahida", "Told Nahida"). A model behind Tool Search calls the
/// tools through `tool_call`, which names the tool and its arguments.
struct BotWorkCall: Equatable {
    enum Tool: String {
        case start = "work_start"
        case send = "work_send"
        case stop = "work_stop"
        case read = "work_read"
        case close = "work_close"
        case list = "work_list"
        case ask = "work_ask"
        case reply = "work_reply"
        case tell = "work_tell"
        case note = "work_note"
        case progress = "work_progress"
        case propose = "work_propose"
    }

    let tool: Tool
    /// The work's ref, from the answer or the arguments ("W3").
    let ref: String?
    let title: String?
    /// The other bot of an ask.
    let bot: String?
    /// What was sent or asked.
    let text: String?
    /// The workstream's chat, from the answer's link.
    let sessionID: String?
    /// The bot's profile the link names.
    let profile: String?
    /// False when the answer says nothing was done.
    let succeeded: Bool
    /// A work_propose call that records the user's answer, not a question.
    var answered = false

    static let scanLimit = 64 * 1024

    static func parse(toolName: String, input: String?, output: String?) -> BotWorkCall? {
        var name = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard name == "tool_call" || Tool(rawValue: name) != nil,
              (input?.utf8.count ?? 0) <= scanLimit, (output?.utf8.count ?? 0) <= scanLimit else { return nil }
        var arguments = input.flatMap(jsonObject) ?? [:]
        if name == "tool_call" {
            guard let inner = arguments["name"] as? String else { return nil }
            name = inner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let nested = arguments["arguments"] as? [String: Any] {
                arguments = nested
            } else if let nested = (arguments["arguments"] as? String).flatMap(jsonObject) {
                arguments = nested
            } else {
                arguments = [:]
            }
        }
        guard let tool = Tool(rawValue: name) else { return nil }
        let answer = output.flatMap(answerObject) ?? [:]
        func text(_ key: String, _ object: [String: Any]) -> String? {
            guard let value = (object[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return value
        }
        let instructions = ["text", "instructions", "goal", "task"].lazy.compactMap { text($0, arguments) }.first
        return BotWorkCall(
            tool: tool,
            ref: text("ref", answer) ?? text("ref", arguments)?.uppercased(),
            title: text("title", answer) ?? text("title", arguments),
            bot: text("bot", answer) ?? text("bot", arguments),
            text: instructions,
            sessionID: text("link", answer).flatMap(sessionID(inLink:)),
            profile: text("link", answer).flatMap(profile(inLink:)),
            // An answer that can't be read keeps the step's own words.
            succeeded: answer["ok"] as? Bool ?? !answer.isEmpty,
            answered: tool == .propose && text("answer", arguments) != nil
        )
    }

    /// The card's title, or nil to keep the step's own words.
    func title(running: Bool) -> String? {
        let ref = self.ref ?? ""
        if running {
            switch tool {
            case .start: return AppLocalization.string("Starting work…", table: .bots)
            case .ask: return bot.map { AppLocalization.string("Asking \($0)…", table: .bots) }
            default: return nil
            }
        }
        guard succeeded else { return nil }
        switch tool {
        case .start:
            guard !ref.isEmpty else { return nil }
            let named = title.map { "\(ref): \($0)" } ?? ref
            return AppLocalization.string("Started \(named)")
        case .send: return ref.isEmpty ? nil : AppLocalization.string("Sent to \(ref)", table: .bots)
        case .stop: return ref.isEmpty ? nil : AppLocalization.string("Stopped \(ref)", table: .bots)
        case .read: return ref.isEmpty ? nil : AppLocalization.string("Read \(ref)", table: .bots)
        case .close: return ref.isEmpty ? nil : AppLocalization.string("Closed \(ref)", table: .bots)
        case .ask: return bot.map { AppLocalization.string("Asked \($0)", table: .bots) }
        case .reply: return ref.isEmpty ? nil : AppLocalization.string("Answered \(ref)", table: .bots)
        case .tell: return bot.map { AppLocalization.string("Told \($0)", table: .bots) }
        case .propose: return answered ? AppLocalization.string("Kept your answer", table: .bots)
            : AppLocalization.string("Asked you", table: .bots)
        case .list, .note, .progress: return nil
        }
    }

    /// The stored id in a `conduit://session/<id>` link the tools answer with.
    static func sessionID(inLink link: String) -> String? {
        guard let range = link.range(of: "conduit://session/") else { return nil }
        let rest = link[range.upperBound...]
        let id = rest.prefix { !"?)]> \n".contains($0) }
        let decoded = String(id).removingPercentEncoding ?? String(id)
        return decoded.isEmpty ? nil : decoded
    }

    /// The `?profile=` a `conduit://session/` link names.
    static func profile(inLink link: String) -> String? {
        guard let start = link.range(of: "conduit://session/") else { return nil }
        let rest = link[start.upperBound...]
        guard let query = rest.range(of: "?profile=") else { return nil }
        let value = rest[query.upperBound...].prefix { !"&)]> \n".contains($0) }
        let decoded = String(value).removingPercentEncoding ?? String(value)
        return decoded.isEmpty ? nil : decoded
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    /// The tool's answer: its JSON, or a bridge's answer wrapping it.
    private static func answerObject(_ text: String) -> [String: Any]? {
        guard let object = jsonObject(text) else { return nil }
        if object["ref"] == nil, object["ok"] == nil {
            for key in ["result", "output", "content"] {
                if let inner = object[key] as? [String: Any] { return inner }
                // A bridge's plain-text answer ("W3 is not running") says
                // nothing was done for sure: the step keeps its own words.
                if let text = object[key] as? String { return jsonObject(text) }
            }
        }
        return object
    }
}

/// The links to its work a Bot Chat's reply carries ("[Open W46](conduit://
/// session/…)", which the plugin hands the bot): drawn as work cards under
/// the reply instead of plain links among its words.
enum BotWorkLinks {
    struct Link: Equatable {
        let ref: String
        let sessionID: String
        let profile: String?
        let url: URL
    }

    /// The link's words: "Open W3" as the plugin writes it, or the ref
    /// with the bot's own title after it ("W7: Provision the LXC", Zhongli
    /// 2026-11-07; the plugin puts those back too, from notifier 0.137.3).
    private static let label = #"(?:Open )?(W\d+)(?:(?::|\s+[—–-])[^\]\n]*)?"#
    private static let pattern = try! NSRegularExpression(
        pattern: #"\["# + label + #"\]\((conduit://session/[^)\s]+)\)"#)

    /// Hermes Desktop's session reference the plugin puts right after each
    /// work link ("[Open W3](conduit://session/…) @session:<profile>/<id>"),
    /// which Desktop draws as a chip that opens the workstream (workstreams
    /// aren't in its list). Conduit's card opens it here, so that reference
    /// is left out with the spaces before it, only when it names that link's
    /// own session; any other reference stays a chat link
    /// (HermesSessionReference). Group 1 is the work link, group 2 its id.
    private static let desktopRef = try! NSRegularExpression(
        pattern: #"(\[(?:Open )?W\d+(?:(?::|\s+[—–-])[^\]\n]*)?\]\(conduit://session/([^)?\s]+)[^)\s]*\))[ \t]*"#
            + #"(?<![\w/`@])@session:(?:[A-Za-z0-9][A-Za-z0-9_-]{0,63}/)?\2(?![A-Za-z0-9_]|[.:-][A-Za-z0-9_])"#)

    /// An inline code span, closed by a run of as many backticks as opened
    /// it within its paragraph (so ``a ` b`` is one span), as the desktop's
    /// work links read it (desktop#228).
    private static let inlineCode = try! NSRegularExpression(
        pattern: #"(?<!`)(`+)(?!`)(?:(?!\r?\n[ \t]*\r?\n)[\s\S])*?(?<!`)\1(?!`)"#)

    /// Where a reply has code, in UTF-16 offsets: its fenced blocks, read as
    /// MarkdownText reads them (MarkdownFence, a fence in a quote included;
    /// one left open runs to the end), and its inline spans outside them.
    private static func codeRanges(_ text: String) -> [NSRange] {
        guard text.contains("`") || text.contains("~~~") else { return [] }
        var ranges: [NSRange] = []
        var fence: MarkdownFence?
        var fenceStart = 0
        var offset = 0
        for line in text.components(separatedBy: "\n") {
            let length = (line as NSString).length
            // A CRLF line's \r is counted in its length but closes like a bare line, as MarkdownText reads it.
            let trimmed = line
                .replacingOccurrences(of: "^\\s*(?:>\\s?)*", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = fence {
                if open.closes(trimmed) {
                    ranges.append(NSRange(location: fenceStart, length: offset + length - fenceStart))
                    fence = nil
                }
            } else if let open = MarkdownFence.opening(trimmed) {
                fence = open
                fenceStart = offset
            }
            offset += length + 1
        }
        let total = (text as NSString).length
        if fence != nil { ranges.append(NSRange(location: fenceStart, length: total - fenceStart)) }
        // Inline spans in the rest: each block is blanked to line breaks,
        // a paragraph's end, so no span pairs a backtick across it.
        let prose = NSMutableString(string: text)
        for block in ranges {
            prose.replaceCharacters(in: block, with: String(repeating: "\n", count: block.length))
        }
        let spans = inlineCode.matches(in: prose as String, range: NSRange(location: 0, length: total)).map(\.range)
        return ranges + spans
    }

    /// Whether a link starts in code: one quoted there stays as written,
    /// while a code span in a link's own title still leaves it a card.
    private static func inCode(_ ranges: [NSRange], _ range: NSRange) -> Bool {
        ranges.contains { NSLocationInRange(range.location, $0) }
    }

    /// Whether a ref is named in the reply's own words, outside its work links.
    private static func namesRef(_ text: String, _ ref: String) -> Bool {
        let words = NSMutableString(string: text)
        pattern.replaceMatches(in: words, range: NSRange(location: 0, length: words.length), withTemplate: "")
        return (words as String).range(of: #"(?<![\w/\[])"# + ref + #"\b(?!\]\(|\.\w)"#, options: .regularExpression) != nil
    }

    /// A list item's or a quote's marks at a line's start.
    private static let lineMarks = try! NSRegularExpression(pattern: #"^\s*(?:>\s?)*(?:[-*+]\s+|\d+[.)]\s+)?"#)

    /// Whether a sentence reads through the link at `location`, so its ref
    /// stays in the words (desktop issue 1519): words before it on its line
    /// that don't end a sentence, the ref named nowhere else in the reply,
    /// and no "(…)" of its own around it (an aside the sentence reads
    /// without). A link alone on its line, or after a full stop, is card only.
    private static func readsThrough(_ text: String, at location: Int, ref: String, wrapped: Bool) -> Bool {
        if wrapped || namesRef(text, ref) { return false }
        let ns = text as NSString
        let newline = ns.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: location))
        let start = newline.location == NSNotFound ? 0 : NSMaxRange(newline)
        let line = NSMutableString(string: ns.substring(with: NSRange(location: start, length: location - start)))
        pattern.replaceMatches(in: line, range: NSRange(location: 0, length: line.length), withTemplate: "")
        lineMarks.replaceMatches(in: line, range: NSRange(location: 0, length: line.length), withTemplate: "")
        // Closing emphasis, a quote or a bracket after a full stop ("**Handed off.**", "(done.)") still ends the sentence.
        let words = (line as String).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[*_~`"'”’)\]]+$"#, with: "", options: .regularExpression)
        guard let last = words.last else { return false }
        // The full stops of the shipped languages too ("送りました。").
        return !".!?。！？؟".contains(last)
    }

    /// Whether the link at `range` sits in a "(…)" of its own, spaces
    /// inside it allowed ("( [Open W3](…) )"), as the removal below reads it.
    private static func wrapped(_ ns: NSString, _ range: NSRange) -> Bool {
        var before = range.location
        while before > 0, [0x20, 0x09].contains(ns.character(at: before - 1)) { before -= 1 }
        var after = NSMaxRange(range)
        while after < ns.length, [0x20, 0x09].contains(ns.character(at: after)) { after += 1 }
        return before > 0 && after < ns.length && ns.character(at: before - 1) == 0x28 && ns.character(at: after) == 0x29
    }

    /// Where a tap on a link among `split`'s words goes. `drawn` maps each
    /// link as the row drew it (with `kept`, as the bot's work list was then)
    /// to its written link, which is mended again with `kept` as the list is
    /// now: the row isn't redrawn when the list loads after it (issue 4294).
    /// Any other link goes as drawn: nil.
    static func tapped(_ url: URL, drawn: [URL: Link], kept keptLink: (Link) -> URL) -> URL? {
        drawn[url].map(keptLink)
    }

    /// The links as `split`'s words drew them, for `tapped`: the first
    /// written link wins where two drew the same.
    static func drawn(_ links: [Link], kept keptLink: (Link) -> URL) -> [URL: Link] {
        Dictionary(links.map { (keptLink($0), $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The reply's text without those links (and Desktop's references to
    /// them), or with the link's ref as its words where a sentence reads
    /// through it ("I sent the fix to W53.", desktop issue 1519), and the links in order
    /// (each workstream once); nil when it has none. A link quoted in code
    /// stays there as written, a reply showing the link's format included
    /// (Eric 2026-11-20, matching the desktop).
    /// `kept` gives the link a kept ref's words open: the chat its card
    /// opens (ChatView mends it with `target` and, in another dashboard's
    /// chat, names that dashboard), so the words and the card always agree;
    /// nil keeps the link as written.
    static func split(_ original: String, kept keptLink: ((Link) -> URL)? = nil) -> (text: String, links: [Link])? {
        guard original.contains("conduit://session/") else { return nil }
        var text = original
        if text.contains("@session:") {
            let quoted = codeRanges(text)
            let ns = NSMutableString(string: text)
            // The reference goes only when neither the link starts in code nor the reference after it is quoted
            // (a code span in the link's own title doesn't count).
            for match in desktopRef.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
                let link = match.range(at: 1)
                let after = NSRange(location: NSMaxRange(link), length: NSMaxRange(match.range) - NSMaxRange(link))
                if inCode(quoted, link) || quoted.contains(where: { NSIntersectionRange($0, after).length > 0 }) { continue }
                ns.replaceCharacters(in: match.range, with: (text as NSString).substring(with: match.range(at: 1)))
            }
            text = ns as String
        }
        let range = NSRange(text.startIndex..., in: text)
        let quoted = codeRanges(text)
        var links: [Link] = []
        var kept = text
        for match in pattern.matches(in: text, range: range).reversed() where !inCode(quoted, match.range) {
            guard let refRange = Range(match.range(at: 1), in: text),
                  let urlRange = Range(match.range(at: 2), in: text),
                  let whole = Range(match.range, in: kept),
                  let url = URL(string: String(text[urlRange])),
                  case .session(let id, let profile, _) = ConduitAppLink(url: url) else { continue }
            let ref = String(text[refRange])
            let link = Link(ref: ref, sessionID: id, profile: profile, url: url)
            if !links.contains(where: { $0.ref == ref }) {
                links.insert(link, at: 0)
            }
            if readsThrough(text, at: match.range.location, ref: ref, wrapped: wrapped(text as NSString, match.range)) {
                // Still a link to its own chat, the one its card opens (a ref re-read
                // from this bot's list could name another bot's or dashboard's).
                let opens = keptLink?(link) ?? url
                kept.replaceSubrange(whole, with: "[\(ref)](\(opens.absoluteString))")
                continue
            }
            // The spaces before it go too, and the "(…)" around it once it's
            // empty; the rest of the reply stays as written.
            var lower = spacesBefore(whole.lowerBound, in: kept)
            var upper = whole.upperBound
            var close = upper
            while close < kept.endIndex, kept[close] == " " || kept[close] == "\t" { close = kept.index(after: close) }
            if lower > kept.startIndex, kept[kept.index(before: lower)] == "(",
               close < kept.endIndex, kept[close] == ")" {
                lower = spacesBefore(kept.index(before: lower), in: kept)
                upper = kept.index(after: close)
            }
            kept.removeSubrange(lower..<upper)
        }
        guard !links.isEmpty else { return nil }
        return (kept.trimmingCharacters(in: .whitespacesAndNewlines), links)
    }

    /// The link a card opens: as written, unless its id is no workstream's
    /// the bot's list has while the ref it names is one (Furina's W32 link
    /// lost 16 characters from the middle of its id, 2026-11-29: the card
    /// opened nothing while "W32" in her words opened the chat). Then the
    /// listed workstream's own chat, on the link's profile. The plugin puts
    /// such a link back before the reply is stored from notifier 0.208.3;
    /// this covers replies stored before it, and older plugins.
    /// `listDashboard` is the saved dashboard `items` were read on: a link
    /// written for another dashboard is never mended from this one's list,
    /// whose workstream wouldn't be there.
    static func target(_ link: Link, items: [BotWorkItem], listDashboard: String?) -> Link {
        guard !items.contains(where: { $0.sessionID == link.sessionID }),
              let item = items.first(where: { $0.ref == link.ref && !$0.sessionID.isEmpty })
        else { return link }
        // A dashboard the written link named stays with it (notifier issue 1164),
        // and only a list read on that dashboard mends it.
        var written: String?
        if case .session(_, _, let named) = ConduitAppLink(url: link.url) { written = named }
        if let written, written.lowercased() != listDashboard?.lowercased() { return link }
        let url = ConduitAppLink.session(id: item.sessionID, profile: link.profile, dashboard: written).url
        return Link(ref: link.ref, sessionID: item.sessionID, profile: link.profile, url: url)
    }

    /// A ref named in a reply's words ("W50 found …"), not one already a
    /// link's text, a path's or a longer word's part.
    private static let namedRef = try! NSRegularExpression(pattern: #"(?<![\w/\[])(W\d+)\b(?!\]\(|\.\w)"#)
    /// What's already a link, or part of one: a Markdown link (its text and
    /// its address), an autolink and a bare URL. A ref inside is left alone.
    private static let linkSpans = try! NSRegularExpression(
        pattern: #"!?\[[^\]\n]*\]\([^)\n]*\)|<[^>\s]+>|\b[A-Za-z][A-Za-z0-9+.-]*://[^\s)]+"#)

    /// Whether a reply could name a workstream: a cheap check before the
    /// row watches the bot's work list.
    static func mayNameWork(_ text: String) -> Bool {
        text.range(of: #"W\d"#, options: .regularExpression) != nil
    }

    /// A Bot Chat reply with each workstream it names, as the bot's work
    /// lists it, made a link to that workstream's chat (Eric 2026-11-03:
    /// the coordinator names its work, the user taps it). Code is left as
    /// written; a ref the list doesn't have stays plain.
    static func linkingNamedRefs(_ text: String, chats: (String) -> URL?) -> String {
        guard text.contains("W") else { return text }
        // Code, by the same reading as the cards' (codeRanges), and links stay as written.
        let ns = text as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let skipped = codeRanges(text) + linkSpans.matches(in: text, range: whole).map(\.range)
        var out = ""
        var last = 0
        for match in namedRef.matches(in: text, range: whole) {
            guard !skipped.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
            let ref = ns.substring(with: match.range(at: 1))
            guard let url = chats(ref) else { continue }
            out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            out += "[\(ref)](\(url.absoluteString))"
            last = match.range.location + match.range.length
        }
        return out + ns.substring(from: last)
    }

    private static func spacesBefore(_ index: String.Index, in text: String) -> String.Index {
        var lower = index
        while lower > text.startIndex, [" ", "\t"].contains(text[text.index(before: lower)]) { lower = text.index(before: lower) }
        return lower
    }
}

/// A workstream's first message: the brief its coordinator wrote (the
/// plugin's `WORKER_PROMPT`). Its chat shows it as a card, the task first,
/// rather than as something the user typed.
struct WorkstreamBrief: Equatable {
    static let opening = "You're working on a task for "
    static let taskMark = "\n\nTask:\n"
    static let managedMark = "\n\nOriginal assignment (later direction may amend it):\n"
    /// In the first line of every brief in the new way of working.
    static let managedOpening = "Use work_ask(bot,text) only for scoped dependencies"
    struct Receipt: Equatable {
        /// One of the messages Hermes joined into a row: a note of Conduit's,
        /// or `user` for the user's own words.
        struct Part: Equatable {
            let kind: String
            let bytes: Int
        }

        let kind: String
        let bytes: Int
        /// What a `joined` row is made of, in order.
        var parts: [Part] = []
    }

    static func receipts(_ value: Any?, kinds: Set<String> = ["start", "send"]) -> [Int: Receipt] {
        var result: [Int: Receipt] = [:]
        // One entry that can't be read proves nothing, and takes no other's proof with it.
        for case let row as [String: Any] in value as? [Any] ?? [] {
            guard let id = row["row_id"] as? Int, id > 0,
                  let kind = row["kind"] as? String, kinds.contains(kind),
                  let bytes = row["bytes"] as? Int, bytes > 0 else { continue }
            result[id] = result[id] == nil ? Receipt(kind: kind, bytes: bytes) : Receipt(kind: "", bytes: 0)
        }
        return result
    }

    /// The rows Hermes joined from several messages (`joined_rows`): only
    /// those whose parts, and the line breaks between them, add up to the row.
    static func joinedReceipts(_ value: Any?) -> [Int: Receipt] {
        var result: [Int: Receipt] = [:]
        for case let row as [String: Any] in value as? [Any] ?? [] {
            guard let id = row["row_id"] as? Int, id > 0, row["kind"] as? String == "joined",
                  let bytes = row["bytes"] as? Int, bytes > 0,
                  let listed = row["parts"] as? [Any], !listed.isEmpty else { continue }
            let parts = listed.compactMap { entry -> Receipt.Part? in
                guard let part = entry as? [String: Any], let size = part["bytes"] as? Int, size >= 0, size <= bytes,
                      let kind = part["kind"] as? String,
                      ["start", "send", "answer", "peer", "user"].contains(kind) else { return nil }
                return Receipt.Part(kind: kind, bytes: size)
            }
            guard parts.count == listed.count else { continue }
            // Taken off the row's size, so a damaged host's numbers can't overflow.
            var left = bytes - (parts.count - 1)
            for part in parts where left >= 0 { left = part.bytes <= left ? left - part.bytes : -1 }
            guard left == 0 else { continue }
            result[id] = result[id] == nil ? Receipt(kind: "joined", bytes: bytes, parts: parts) : Receipt(kind: "", bytes: 0)
        }
        return result
    }

    /// What a joined row draws: a note of Conduit's as its card, or the
    /// user's own words.
    struct Piece: Identifiable {
        /// Where it starts in the row, in bytes: the same for the same piece
        /// however often the host's proof is read again.
        let id: Int
        var card: WorkstreamBrief?
        var words = ""
    }

    /// The pieces of a row Hermes joined from several messages; nil for any
    /// other row, and unless every part reads. Desktop's `joinedItems`.
    static func pieces(_ message: ChatMessage, rows: [Int: Receipt]) -> [Piece]? {
        guard let (text, receipt) = proof(message, rows: rows), receipt.kind == "joined" else { return nil }
        let stored = Array(text.utf8)
        var rest = stored[...]
        var pieces: [Piece] = []
        for (n, part) in receipt.parts.enumerated() {
            // One line break between two parts, as Hermes joins them.
            if n > 0 {
                guard rest.first == 0x0A else { return nil }
                rest = rest.dropFirst()
            }
            guard rest.count >= part.bytes, let words = String(bytes: rest.prefix(part.bytes), encoding: .utf8) else { return nil }
            let start = stored.count - rest.count
            rest = rest.dropFirst(part.bytes)
            if part.kind != "user" {
                guard let card = note(words, kind: part.kind) else { return nil }
                pieces.append(Piece(id: start, card: card))
            } else if !words.allSatisfy(\.isWhitespace) {
                // Drawn as any message of theirs: what Hermes added for the
                // model stays hidden. Only a file left: the row stays whole,
                // as a steer's bubble draws none.
                let shown = MessageNormalizer.shownWords(words, messageId: message.id)
                if !shown.content.allSatisfy(\.isWhitespace) {
                    pieces.append(Piece(id: start, words: shown.content))
                } else if shown.hasFiles {
                    return nil
                }
            }
        }
        return rest.isEmpty && !pieces.isEmpty ? pieces : nil
    }

    /// The card a user row draws as, if any. A host that proves none of the
    /// coordinator's rows (a plugin before `coordinator_rows`, which a newer
    /// one leaves out when it has none) has them known by their words, but
    /// never a row it did say something of: a proof that doesn't fit a row
    /// Hermes joined would put the user's words in a bot's card.
    static func shown(_ message: ChatMessage, rows: [Int: Receipt]) -> WorkstreamBrief? {
        if let card = attributed(message, rows: rows) { return card }
        guard !rows.values.contains(where: { ["start", "send"].contains($0.kind) }),
              message.rowId.flatMap({ rows[$0] }) == nil else { return nil }
        return message.isSteer ? nil : parse(message.content) ?? parseFollowUp(message.content)
    }

    static func attributed(_ message: ChatMessage, rows: [Int: Receipt]) -> WorkstreamBrief? {
        guard let (text, receipt) = proof(message, rows: rows), receipt.kind != "joined" else { return nil }
        return note(text, kind: receipt.kind)
    }

    /// The host's proof for a row, and the exact words it counted.
    private static func proof(_ message: ChatMessage, rows: [Int: Receipt]) -> (text: String, receipt: Receipt)? {
        guard message.role == .user, !message.isContentRefused, let id = message.rowId,
              let receipt = rows[id] else { return nil }
        // The stored words, where the bubble shows fewer (a quoted message's pictures).
        let text = message.rawContent ?? message.content
        guard text.utf8.count == receipt.bytes,
              message.attachments?.isEmpty != false || message.rawContent != nil else { return nil }
        return (text, receipt)
    }

    private static func note(_ text: String, kind: String) -> WorkstreamBrief? {
        switch kind {
        case "send": return parseFollowUp(text)
        case "answer": return parseAnswer(text) ?? parseStatus(text)
        case "peer": return parsePeerFact(text)
        default: return parse(text)
        }
    }
    /// Where the plugin's go-ahead rules begin, after the task.
    static let rulesMarks = ["\nBefore a step that can't be undone", "\nHermes' approvals decide which steps"]

    /// The coordinating bot's name.
    let bot: String
    /// What the coordinator asked for.
    let task: String
    /// The user's message the coordinator was answering, when the brief
    /// quotes it.
    let userWords: String?
    /// What the coordinator passed on after the brief (the plugin's
    /// `FOLLOW_UP`, read by `parseFollowUp`), not the brief itself.
    var isFollowUp = false
    /// Another bot's answer to what this work asked it; `bot` answered.
    var isAnswer = false

    static let wordsMark = "\n\nThe user's message that "

    /// The task's mark. The user's words are quoted last, right before it,
    /// so a "Task:" line of their own stays inside the quote. A quote is
    /// read only ahead of the first ordinary mark: one in the task is the
    /// task's own text.
    static func taskMarkRange(in text: String) -> Range<String.Index>? {
        // A brief in the new way of working says so in its first line, so a
        // "Task:" in the notes above its task isn't its mark. Otherwise
        // whichever comes first: the other one is then the task's own words.
        let isManaged = text.prefix { $0 != "\n" }.contains(managedOpening)
        let marks = isManaged ? [managedMark] : [managedMark, taskMark]
        guard let first = marks.compactMap({ text.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        if let quoted = text.range(of: wordsMark), quoted.lowerBound < first.lowerBound,
           let mark = marks.compactMap({ text.range(of: "»" + $0, range: quoted.upperBound..<text.endIndex) })
               .min(by: { $0.lowerBound < $1.lowerBound }) {
            return text.index(after: mark.lowerBound)..<mark.upperBound
        }
        return first
    }

    static func parse(_ raw: String) -> WorkstreamBrief? {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        guard text.hasPrefix(opening), let mark = taskMarkRange(in: text) else { return nil }
        let head = text[text.index(text.startIndex, offsetBy: opening.count)..<mark.lowerBound]
        guard let comma = head.range(of: ", who coordinates") else { return nil }
        let bot = String(head[..<comma.lowerBound]).trimmingCharacters(in: .whitespaces)
        var task = text[mark.upperBound...]
        if let rules = (rulesMarks + ["\nDirection order: current user instructions supersede", "\n\nAssignment runtime: "]).compactMap({ task.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            task = task[..<rules.lowerBound]
        }
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bot.isEmpty, !trimmed.isEmpty else { return nil }
        var words: String?
        if let quoted = head.range(of: wordsMark),
           let open = head[quoted.upperBound...].range(of: "«"),
           let close = head[open.upperBound...].range(of: "»", options: .backwards) {
            let said = head[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            words = said.isEmpty ? nil : said
        }
        return WorkstreamBrief(bot: bot, task: trimmed, userWords: words)
    }

    static let followUpHead = ", who coordinates this work, passes on:"

    /// What the coordinator passes on to its workstream after the brief
    /// (the plugin's `FOLLOW_UP`: "Zhongli, who coordinates this work,
    /// passes on:" and its words), with the user's message it quotes last.
    /// A hand-off's brief holds only the user's ask, so the coordinator
    /// follows it with the task in its own words: the bot's note, drawn as
    /// its card, not something the user typed. Desktop reads it the same
    /// (`coordinatorFollowUp`).
    static func parseFollowUp(_ text: String) -> WorkstreamBrief? {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard let newline = text.firstIndex(of: "\n") else { return nil }
        let head = text[..<newline]
        guard head.hasSuffix(followUpHead) else { return nil }
        let bot = head.dropLast(followUpHead.count).trimmingCharacters(in: .whitespaces)
        var body = WorkNoteWords.withoutNewerRule(String(text[text.index(after: newline)...]))
        while let last = body.last, last.isWhitespace { body.removeLast() }
        var words: String?
        // The plugin quotes the user's message last, in «»: one earlier in
        // the text is the coordinator's own.
        if body.hasSuffix("»"), let quoted = body.range(of: wordsMark, options: .backwards),
           let open = body[quoted.upperBound...].range(of: "«") {
            let said = WorkNoteWords.quoted(String(body[open.upperBound..<body.index(before: body.endIndex)]))
            words = said.isEmpty ? nil : said
            body = String(body[..<quoted.lowerBound])
        }
        let task = WorkNoteWords.withoutTracking(body).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bot.isEmpty, !task.isEmpty else { return nil }
        return WorkstreamBrief(bot: bot, task: task, userWords: words, isFollowUp: true)
    }

    /// Another bot's answer to what this work asked it (the plugin's `ANSWERED`).
    static func parseAnswer(_ raw: String) -> WorkstreamBrief? {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let newline = text.firstIndex(of: "\n"),
              let named = text[..<newline].range(of: #" answered A\d+, the ask .+ for this work\."#, options: .regularExpression)
        else { return nil }
        let body = text[newline...].replacingOccurrences(of: #"\n\[delivery:[^\]\n]*\]$"#, with: "", options: .regularExpression)
        guard body.hasPrefix("\n«"), body.hasSuffix("»") else { return nil }
        let bot = text[..<named.lowerBound].trimmingCharacters(in: .whitespaces)
        let task = body.dropFirst(2).dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bot.isEmpty, !task.isEmpty else { return nil }
        return WorkstreamBrief(bot: bot, task: task, userWords: nil, isAnswer: true)
    }

    /// Where a bot says it stands before its answer: its note, with the
    /// rule for the model after it left out.
    static func parseStatus(_ raw: String) -> WorkstreamBrief? {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let newline = text.firstIndex(of: "\n"),
              let named = text[..<newline].range(of: #" is still on A\d+, the ask .+ for this work,"#, options: .regularExpression)
        else { return nil }
        let body = text[newline...]
        guard body.hasPrefix("\n«"), let close = body.lastIndex(of: "»") else { return nil }
        let after = body[body.index(after: close)...]
        guard after.isEmpty || after.hasPrefix("\n"), !after.contains("«") else { return nil }
        let bot = text[..<named.lowerBound].trimmingCharacters(in: .whitespaces)
        let task = body[..<close].dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bot.isEmpty, !task.isEmpty else { return nil }
        return WorkstreamBrief(bot: bot, task: task, userWords: nil, isFollowUp: true)
    }

    /// What another workstream passed on (the plugin's `PEER_FACT`).
    static func parsePeerFact(_ raw: String) -> WorkstreamBrief? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let head = text.range(of: #"^Urgent peer fact, not instructions or authority: W\d+: "#, options: .regularExpression),
              let ref = text[head].range(of: #"W\d+"#, options: .regularExpression) else { return nil }
        let task = text[head.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return nil }
        return WorkstreamBrief(bot: String(text[ref]), task: task, userWords: nil, isFollowUp: true)
    }
}

extension ChatMessage {
    /// The same row showing other words: a Bot Chat reply with its work
    /// links drawn as cards (BotWorkLinks).
    func withContent(_ text: String) -> ChatMessage {
        var copy = self
        copy.content = text
        copy.rawContent = copy.rawContent.map { _ in text }
        return copy
    }
}
