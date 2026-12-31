//
//  Models.swift
//  Conduit
//
//  Data models matching the Hermes gateway JSON-RPC protocol.
//  Ported from TypeScript types but using Swift idioms (Codable, enums, structs).
//

import Foundation
import SwiftUI

// MARK: - Core Types

enum MessageRole: String, Codable, Equatable {
    case user
    case assistant
    case reasoning
    case system
    case partial
    case tool
    case clarify
    case approval
    /// A private-input prompt from a Hermes server→client request: sudo
    /// password, skill/setup secret, password-manager unlock, a website's
    /// login or its one-time code.
    case inputPrompt
    /// Hermes connecting something for the model and waiting on the user:
    /// an app sign-in, an MCP server's setup, a catalog install or the
    /// apps directory (`connection.request`, ConnectionActivity).
    case connection
}

enum SessionSource: String, Codable, CaseIterable {
    case chat
    /// Saved live voice calls and chats classic Voice started. Never a
    /// Hermes source: Conduit files tagged rows here (see VoiceSessionTag).
    case voice
    /// Background jobs a voice conversation started (tagged, as above).
    case voiceJob = "voice_job"
    case discord
    case telegram
    /// Hermes' other gateway platforms (`gateway.config.Platform` and the
    /// bundled platform plugins), each under its own name and filter
    /// (#1561). Two-backend platforms share one: WhatsApp and WhatsApp
    /// Cloud, iMessage over BlueBubbles or Photon, WeCom and its callback
    /// app. A plugin platform Conduit doesn't know yet stays Other.
    case slack
    case whatsapp
    case signal
    case imessage
    case matrix
    case mattermost
    case teams
    case googleChat = "google_chat"
    case email
    case sms
    case irc
    case line
    case simplex
    case wechat = "weixin"
    case wecom
    case feishu
    case dingtalk
    case qq = "qqbot"
    case yuanbao
    case buzz
    case raft
    case ntfy
    case a2a
    case api
    case webhook
    case cron
    case other

    var label: String {
        switch self {
        case .chat: return AppLocalization.string("Chat")
        case .voice: return AppLocalization.string("Voice")
        case .voiceJob: return AppLocalization.string("Voice Jobs")
        case .discord: return "Discord"
        case .telegram: return "Telegram"
        case .slack: return "Slack"
        case .whatsapp: return "WhatsApp"
        case .signal: return "Signal"
        case .imessage: return "iMessage"
        case .matrix: return "Matrix"
        case .mattermost: return "Mattermost"
        case .teams: return "Microsoft Teams"
        case .googleChat: return "Google Chat"
        case .email: return AppLocalization.string("Email")
        case .sms: return "SMS"
        case .irc: return "IRC"
        case .line: return "LINE"
        case .simplex: return "SimpleX"
        case .wechat: return "WeChat"
        case .wecom: return "WeCom"
        case .feishu: return "Feishu"
        case .dingtalk: return "DingTalk"
        case .qq: return "QQ"
        case .yuanbao: return "Yuanbao"
        case .buzz: return "Buzz"
        case .raft: return "Raft"
        case .ntfy: return "ntfy"
        case .a2a: return "A2A"
        case .api: return "API"
        case .webhook: return AppLocalization.string("Webhook")
        case .cron: return AppLocalization.string("Cron")
        case .other: return AppLocalization.string("Other")
        }
    }

    var iconName: String {
        switch self {
        case .chat: return "bubble.left.fill"
        case .voice: return "waveform"
        case .voiceJob: return "bolt.horizontal.circle.fill"
        case .discord: return "person.2.fill"
        case .telegram: return "paperplane.fill"
        case .slack: return "number"
        case .whatsapp: return "phone.bubble.left.fill"
        case .signal: return "lock.shield.fill"
        case .imessage: return "message.fill"
        case .matrix: return "square.grid.3x3.fill"
        case .mattermost: return "bubble.left.and.bubble.right.fill"
        case .teams: return "person.3.fill"
        case .googleChat: return "text.bubble.fill"
        case .email: return "envelope.fill"
        case .sms: return "iphone.gen3"
        case .irc: return "number.square.fill"
        case .line: return "bubble.right.fill"
        case .simplex: return "lock.fill"
        case .wechat: return "bubble.left.and.bubble.right"
        case .wecom: return "building.2.fill"
        case .feishu: return "bird.fill"
        case .dingtalk: return "bell.fill"
        case .qq: return "person.crop.circle.fill"
        case .yuanbao: return "sparkles"
        case .buzz: return "dot.radiowaves.left.and.right"
        case .raft: return "rectangle.3.group.fill"
        case .ntfy: return "bell.badge.fill"
        case .a2a: return "arrow.left.arrow.right"
        case .api: return "globe"
        case .webhook: return "link"
        case .cron: return "clock.fill"
        case .other: return "questionmark.folder"
        }
    }

    var color: Color {
        switch self {
        case .chat: return .blue
        case .voice: return .teal
        case .voiceJob: return .indigo
        case .discord: return .purple
        case .telegram: return .cyan
        case .slack: return .purple
        case .whatsapp: return .green
        case .signal: return .blue
        case .imessage: return .green
        case .matrix: return .mint
        case .mattermost: return .blue
        case .teams: return .indigo
        case .googleChat: return .green
        case .email: return .orange
        case .sms: return .green
        case .irc: return .gray
        case .line: return .green
        case .simplex: return .indigo
        case .wechat: return .green
        case .wecom: return .blue
        case .feishu: return .blue
        case .dingtalk: return .blue
        case .qq: return .cyan
        case .yuanbao: return .teal
        case .buzz: return .orange
        case .raft: return .brown
        case .ntfy: return .teal
        case .a2a: return .gray
        case .api: return .green
        case .webhook: return .orange
        case .cron: return .pink
        case .other: return .gray
        }
    }
}

extension SessionSource {
    /// Hermes' gateway platforms after Discord and Telegram, in the Chats
    /// filter's default order (#1561).
    static let gatewayPlatforms: [SessionSource] = [
        .slack, .whatsapp, .signal, .imessage, .matrix, .mattermost, .teams, .googleChat,
        .email, .sms, .irc, .line, .simplex, .wechat, .wecom, .feishu, .dingtalk, .qq,
        .yuanbao, .buzz, .raft, .ntfy, .a2a
    ]

    /// Hermes' source for a Kanban worker's transcript. Hermes refuses to
    /// reopen one as a chat (`session.resume` 4132): the board runs it, and
    /// the task's Worker Log shows it.
    static let hermesKanbanSource = "kanban"

    /// Sessions that aren't conversations, which every Hermes picker hides
    /// (Hermes' `INTERNAL_LISTING_SOURCES`): Kanban workers, third-party
    /// tool integrations (`hermes chat --source tool`) and finite one-shot
    /// runs (`chat -q`, `-z`). Lowercased, as Hermes stores them.
    static let hermesInternalSources: Set<String> = [hermesKanbanSource, "tool", "oneshot"]

    /// `exclude_sources` for search: the sessions that aren't conversations.
    static let nonChatExcludedSources = hermesInternalSources.sorted().joined(separator: ",")

    /// `exclude_sources` for the chat lists: cron runs have a list of their
    /// own, and the sessions that aren't conversations stay out, as Hermes
    /// Desktop's sidebar leaves them out.
    static let chatListExcludedSources = "cron,\(nonChatExcludedSources)"

    /// Whether a Hermes session row's `source` is one that isn't a chat.
    static func isHermesInternalSource(_ source: String?) -> Bool {
        guard let source else { return false }
        return hermesInternalSources.contains(source.lowercased())
    }

    /// Whether a session row is a Kanban worker that Hermes stored before it
    /// tagged workers `kanban`. Those ran as `cli` sessions on the
    /// dispatcher's one-line prompt, which is the row's preview; Hermes only
    /// retags the ones whose folder is under the board's workspaces, so the
    /// rest still list as chats (#1459).
    static func isLegacyKanbanWorker(source: String?, preview: String?) -> Bool {
        guard legacyKanbanWorkerSources.contains(source?.lowercased() ?? ""),
              let preview = preview?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              preview.hasPrefix(legacyKanbanWorkerPrompt) else { return false }
        let taskID = preview.dropFirst(legacyKanbanWorkerPrompt.count)
        return !taskID.isEmpty && !taskID.contains(where: \.isWhitespace)
    }

    private static let legacyKanbanWorkerPrompt = "work kanban task "
    /// Where Hermes kept those workers: `cli`, which a peer refresh rewrites
    /// to `local`. A Telegram or cron row that only reads the same is a chat.
    private static let legacyKanbanWorkerSources: Set<String> = ["cli", "local"]
}

struct Attachment: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var uri: String
    var mimeType: String?
    var kind: Kind
    /// A picture Hermes also stored inside the message itself. Chats load
    /// without those copies (#652); this says where to fetch one when its
    /// file is gone from the server.
    var inlineImage: InlineImageRef? = nil
    /// What Hermes' vision saw in a picture, from history saved before
    /// Hermes kept the picture's reference instead (#887). Shown on a long
    /// press and read by VoiceOver.
    var imageDescription: String? = nil
    /// Set on a voice message whose words Hermes writes when it arrives
    /// (VoiceMessageArrival): how long the recording is.
    var voiceSeconds: TimeInterval? = nil
    /// The words heard as it was recorded, when they don't cover all of it.
    var voiceHeard: String? = nil

    enum Kind: String, Codable {
        case image
        case video
        case document
    }
}

/// One picture stored inside a persisted Hermes message: the row's durable
/// id, the picture's place among the row's pictures, and the session and
/// profile whose database holds the row.
struct InlineImageRef: Codable, Equatable, Hashable {
    let sessionId: String
    let profile: String
    let rowId: Int
    let index: Int
}

/// The session and profile a page of persisted rows was read from, so the
/// pictures inside those rows can be fetched again later.
struct TranscriptImageScope: Equatable {
    let sessionId: String
    let profile: String
}

struct ToolActivity: Codable, Equatable {
    var id: String?
    var name: String
    var input: String?
    var output: String?
    var status: Status
    /// How long the call took, in seconds, when Conduit saw it start and
    /// finish or Hermes' history times both ends. Nil when unknown.
    var duration: TimeInterval? = nil
    /// The longest it can last, while it runs and when its arguments say.
    var limit: ToolStepLimit? = nil
    /// How far it last said it is, while it runs.
    var progress: ToolStepProgress? = nil
    /// Its turn ended with the call still running: a replayed start doesn't
    /// give it its limit back (issue 5668).
    var turnEnded: Bool? = nil

    enum Status: String, Codable {
        case running
        case complete
    }
}

struct ReviewActivity: Codable, Equatable {
    var summary: String
    var details: [String]?
    /// Some Hermes versions include the private maintenance transcript as a
    /// child session. When supplied, Conduit can open it directly.
    var fullSessionId: String?
}

struct ReviewSummaryRecord: Codable, Identifiable, Equatable {
    var id: String
    var profile: String
    var sessionId: String
    var timestamp: String
    var activity: ReviewActivity
}

/// One of a chat's own notes (slash command output, /btw and /background
/// answers), saved for the chat because Hermes never stores it (issue 3394).
/// `sessionId` is the chat's durable id when Hermes confirmed one, as a
/// review's is.
struct LocalChatNoteRecord: Codable, Identifiable, Equatable {
    var id: String
    var profile: String
    var sessionId: String
    var timestamp: String
    var content: String
    /// A Hermes notice's look (`HermesNotice.displayKind`), nil for a command's note.
    var displayKind: String? = nil
    /// A Hermes notice's longer explanation.
    var detail: String? = nil
    /// The dashboard whose chat saved a notice: its clear only takes its
    /// own records (issue 4299). Nil on older records and command notes.
    var dashboardID: UUID? = nil
    /// Captured when the row arrived. A copied bot can share the same chat ID.
    var noticeBot: String? = nil

    /// Pre-scope records were shown to the matching chat regardless of its
    /// bot. Accept the same record for update and removal, not just display.
    func matchesNoticeOwner(_ bot: String?) -> Bool {
        noticeBot == bot || (dashboardID == nil && noticeBot == nil)
    }
}

struct ClarifyChoice: Codable, Equatable, Identifiable {
    var label: String
    var value: String
    var id: String { value }
}

/// One question inside a clarification request. Current Hermes gateways send
/// batches (`clarify.request { questions: [...] }`) where each entry carries a
/// gateway-minted `qid`; the legacy scalar payload normalizes into a batch of
/// exactly one of these. `id` is the wire identity — it is what
/// `clarify.respond { question_id }` keys per-question answers by.
struct ClarifyQuestion: Codable, Equatable, Identifiable {
    var id: String
    var question: String
    var choices: [ClarifyChoice]
    var multiSelect: Bool
    var status: Status
    /// The accepted answer exactly as it travels the wire. Multi-select
    /// answers are a JSON array string of chosen values; `ClarifyQuestion`
    /// exposes them through `resolvedAnswer` for display.
    var answer: String?
    var error: String?
    /// True when `id` was minted locally for a legacy scalar payload rather
    /// than supplied by the gateway. Synthetic ids must never ride the wire
    /// as `question_id` — the server has no such qid, and a real gateway
    /// batch can also mint q0-style ids, so the flag (not the id value) is
    /// what routes legacy answers through the request-level respond shape.
    var isSyntheticID: Bool

    enum Status: String, Codable {
        case pending
        case submitting
        case answered
        case error
        case expired
    }

    enum CodingKeys: String, CodingKey {
        case id, question, choices, status, answer, error, isSyntheticID
        case multiSelect = "multi_select"
    }

    /// True when the question offers no choices and expects typed text.
    var isFreeText: Bool { choices.isEmpty }

    /// Whether this question can accept an answer or retry.
    var isAnswerable: Bool { status == .pending || status == .error }

    /// Left blank: a form's field the user didn't fill in, which Hermes
    /// reads as skipped. Its answer is empty, where one answered on another
    /// device has none.
    var isSkipped: Bool { status == .answered && answer?.isEmpty == true }

    init(
        id: String,
        question: String,
        choices: [ClarifyChoice],
        multiSelect: Bool = false,
        status: Status = .pending,
        answer: String? = nil,
        error: String? = nil,
        isSyntheticID: Bool = false
    ) {
        self.id = id
        self.question = question
        self.choices = choices
        self.multiSelect = multiSelect
        self.status = status
        self.answer = answer
        self.error = error
        self.isSyntheticID = isSyntheticID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        question = try container.decode(String.self, forKey: .question)
        choices = try container.decode([ClarifyChoice].self, forKey: .choices)
        multiSelect = try container.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        status = try container.decodeIfPresent(Status.self, forKey: .status) ?? .pending
        answer = try container.decodeIfPresent(String.self, forKey: .answer)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        isSyntheticID = try container.decodeIfPresent(Bool.self, forKey: .isSyntheticID) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(question, forKey: .question)
        try container.encode(choices, forKey: .choices)
        if multiSelect { try container.encode(true, forKey: .multiSelect) }
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(answer, forKey: .answer)
        try container.encodeIfPresent(error, forKey: .error)
        if isSyntheticID { try container.encode(true, forKey: .isSyntheticID) }
    }

    /// The accepted answer in display form. A multi-select wire answer is a
    /// JSON array of chosen values, rendered back in gateway choice order —
    /// restored answers from any surface then always read consistently.
    var resolvedAnswer: String? {
        guard let answer, !answer.isEmpty else { return nil }
        guard multiSelect,
              let data = answer.data(using: .utf8),
              let values = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return answer
        }
        let selected = Set(values)
        var labels = choices.filter { selected.contains($0.value) }.map(\.label)
        for value in values where !choices.contains(where: { $0.value == value }) {
            // Values that matched no offered choice keep their wire order.
            labels.append(value)
        }
        return labels.joined(separator: ", ")
    }

    /// Serializes a multi-select submission into the wire form Hermes' batch
    /// answer parser accepts (a JSON array string of the chosen values).
    static func multiSelectAnswer(_ values: [String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: values) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// A form field's answer from what the user filled in: the picked
    /// choice, or the typed text; a multi-select's picks in choice order,
    /// with any typed text after them. Empty when the field was left blank.
    func formAnswer(picked: Set<String>, typed: String) -> String {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let values = choices.map(\.value).filter { picked.contains($0) }
        guard multiSelect else { return values.first ?? typed }
        let all = typed.isEmpty ? values : values + [typed]
        return all.isEmpty ? "" : Self.multiSelectAnswer(all)
    }
}

/// A clarification request: the gateway's `clarify.request`, normalized into
/// one batch-capable model for both the current `questions[]` protocol and
/// the legacy scalar shape (which becomes a one-question batch). Answering is
/// per question (`clarify.respond { question_id }`); `status` summarizes the
/// request for headers, persistence pruning, and supersede logic.
struct ClarifyActivity: Codable, Equatable {
    var requestId: String
    var questions: [ClarifyQuestion]
    /// Set when the gateway expired the request (`clarify.expire` or an
    /// expired `clarify.respond` outcome). A late answer can never make an
    /// expired request appear successfully answered.
    var isExpired: Bool
    var error: String?

    enum Status: String, Codable {
        case pending
        case submitting
        case answered
        case error
        case expired
    }

    init(
        requestId: String,
        questions: [ClarifyQuestion],
        isExpired: Bool = false,
        error: String? = nil
    ) {
        self.requestId = requestId
        self.questions = questions
        self.isExpired = isExpired
        self.error = error
    }

    /// Convenience for single-question producers (the push-relay payload and
    /// tests) that normalizes into a one-question batch. The locally minted
    /// "q0" identity is marked synthetic: it must never ride the wire as
    /// `question_id`, because the gateway has no such qid.
    init(
        requestId: String,
        question: String,
        choices: [ClarifyChoice],
        multiSelect: Bool = false,
        status: ClarifyQuestion.Status = .pending,
        answer: String? = nil,
        error: String? = nil
    ) {
        self.init(
            requestId: requestId,
            questions: [
                ClarifyQuestion(
                    id: "q0",
                    question: question,
                    choices: choices,
                    multiSelect: multiSelect,
                    status: status,
                    answer: answer,
                    error: error,
                    isSyntheticID: true
                )
            ],
            error: nil
        )
    }

    /// Request-level status, derived so a partially answered batch stays
    /// presentable: one locked sub-question never marks the card ANSWERED,
    /// and a question that still needs input outranks one that errored. A
    /// per-question expired state derives expired even if the flag was lost
    /// (e.g. a legacy cache migration) — an expired question must never
    /// re-open as answerable.
    var status: Status {
        if isExpired || questions.contains(where: { $0.status == .expired }) { return .expired }
        let statuses = questions.map(\.status)
        if statuses.contains(.submitting) { return .submitting }
        if !statuses.isEmpty && statuses.allSatisfy({ $0 == .answered }) { return .answered }
        if statuses.contains(.pending) { return .pending }
        if statuses.contains(.error) { return .error }
        return .pending
    }

    /// Whether any question is currently answerable. Request-level expiry
    /// suppresses every sibling, while an expired sibling does not suppress
    /// active questions in the same batch.
    var needsAnswer: Bool {
        !isExpired && questions.contains(where: \.isAnswerable)
    }

    /// Whether the card is unresolved for persistence/pruning. Submitting
    /// questions are not answerable yet, but must survive until their result
    /// is known (or resume resets them to pending).
    var hasPendingDecision: Bool {
        !isExpired && questions.contains { $0.isAnswerable || $0.status == .submitting }
    }

    /// Whether the session authority's list of open questions speaks for
    /// the card: a relay card (`conduit-push-…`) was asked by another Hermes
    /// process, which no resume lists, so its own wait decides it.
    var isTheAuthoritys: Bool {
        !requestId.hasPrefix(PendingDecisionPayload.relayRequestPrefix)
    }

    /// How Hermes names the requests it sends its clients itself.
    static let serverRequestPrefix = "srq-"

    /// Whether the question came as one of those requests: any Hermes that
    /// sends them also lists the ones still open in a resume.
    var isAServerRequest: Bool {
        requestId.hasPrefix(Self.serverRequestPrefix)
    }

    /// The card's user-facing state. A partially active batch can have an
    /// expired sibling while another question still accepts an answer.
    var presentationStatus: Status {
        guard status == .expired, hasPendingDecision else { return status }
        if questions.contains(where: { $0.status == .submitting }) { return .submitting }
        if questions.contains(where: { $0.status == .pending }) { return .pending }
        if questions.contains(where: { $0.status == .error }) { return .error }
        return .expired
    }

    /// Several questions, at least one typed: shown as a form whose fields
    /// are sent together, any of them left blank. A question on its own,
    /// or a batch of choices only, keeps the card that answers each one.
    var isForm: Bool {
        questions.count > 1 && questions.contains(where: \.isFreeText)
    }

    /// Whether `question` may go back blank, which Hermes reads as
    /// skipped: a form's field, or any question Hermes named by its id (a
    /// batch's, on the gateway or through the relay), so its Skip, Skip all
    /// and a spoken "skip" leave it so. A legacy single-question card, whose
    /// id is made up here, answers through a shape that takes no blank, so
    /// it offers no skip (#3080).
    func mayLeaveBlank(_ question: ClarifyQuestion) -> Bool {
        isForm || !question.isSyntheticID
    }

    /// Whether the card offers Skip all: two or more open questions that may
    /// go blank, or on a form one or more, since a form's field has no Skip
    /// of its own and Send can't send a field left blank alone.
    var offersSkipAll: Bool {
        questions.filter { $0.isAnswerable && mayLeaveBlank($0) }.count > (isForm ? 0 : 1)
    }

    /// Visible question text for the transcript row: the joined question
    /// texts, identical to the legacy scalar text for one-question batches.
    var displayQuestion: String {
        questions.map(\.question).joined(separator: "\n")
    }

    /// Correlation text for superseding a pending push-delivered card. The
    /// notifier reduces a batch to its first question, so that is what a live
    /// gateway event must match against.
    var correlationQuestion: String {
        questions.first?.question ?? ""
    }

    // MARK: Codable (with legacy-shape migration)

    private enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case legacyRequestId = "requestId"
        case questions
        case isExpired
        case error
        // Legacy single-question shape.
        case question, choices, status, answer
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let currentID = try container.decodeIfPresent(String.self, forKey: .requestId) {
            requestId = currentID
        } else {
            requestId = try container.decode(String.self, forKey: .legacyRequestId)
        }
        isExpired = try container.decodeIfPresent(Bool.self, forKey: .isExpired) ?? false
        error = try container.decodeIfPresent(String.self, forKey: .error)
        if let questions = try? container.decode([ClarifyQuestion].self, forKey: .questions), !questions.isEmpty {
            self.questions = questions
            return
        }
        // Migration: presentation caches written by older builds stored the
        // legacy single-question fields. Decode what is still usable instead
        // of failing the whole cache load; a degenerate empty-text record
        // yields an empty question list rather than a phantom question, and
        // is expired because a card with nothing to answer would otherwise
        // derive pending and render an inert "needs your input" prompt.
        let question = (try? container.decode(String.self, forKey: .question)) ?? ""
        let choices = (try? container.decode([ClarifyChoice].self, forKey: .choices)) ?? []
        let status = (try? container.decode(ClarifyQuestion.Status.self, forKey: .status)) ?? .pending
        let answer = try? container.decode(String.self, forKey: .answer)
        if question.isEmpty { isExpired = true }
        questions = question.isEmpty
            ? []
            : [
                ClarifyQuestion(
                    id: "q0",
                    question: question,
                    choices: choices,
                    multiSelect: false,
                    status: status,
                    answer: answer,
                    isSyntheticID: true
                )
            ]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(requestId, forKey: .requestId)
        try container.encode(questions, forKey: .questions)
        try container.encode(isExpired, forKey: .isExpired)
        try container.encodeIfPresent(error, forKey: .error)
    }
}

/// A command decision requested by Hermes while a turn is paused. Current
/// gateways identify each queued approval with `request_id`; older gateways
/// omit it and retain session-scoped FIFO behavior.
struct ApprovalActivity: Codable, Equatable {
    var sessionId: String
    var requestId: String? = nil
    var command: String
    var description: String
    var choices: [String]?
    var allowPermanent: Bool
    var smartDenied: Bool
    var status: Status
    var choice: String?
    var error: String?

    enum Status: String, Codable {
        case pending
        case submitting
        case approved
        case rejected
        case expired
        case error
    }

    /// Whether this card still asks what `shown` asked: the same request,
    /// command, explanation and offered choices. A legacy (request-less)
    /// card is updated in place when Hermes announces the next command, so
    /// a tap must only answer the card the person actually read. Status,
    /// the chosen answer and the error are progress, not the question; the
    /// session id is not shown and moves to the durable id on its own.
    func asksSameAs(_ shown: ApprovalActivity) -> Bool {
        requestId == shown.requestId
            && command == shown.command
            && description == shown.description
            && choices == shown.choices
            && allowPermanent == shown.allowPermanent
            && smartDenied == shown.smartDenied
    }
}

/// One private-input prompt Hermes asks through a server→client request
/// (`tui_gateway/contracts/server_requests.py`): `sudo`, `secret`,
/// `vault.unlock_prompt`, `vault.save_login` (a website's login, answered
/// as JSON `{identifier, password}`) or `vault.code` (a website's one-time
/// code), each answered with `{value}` ('' = skip).
///
/// Deliberately NOT Codable: the card is live-only (a resume re-announces
/// it from `open_requests`), so it can never reach the presentation or
/// offline caches. The value the user types never enters this model — it
/// lives in the card's view state and goes straight onto the socket.
struct InputPromptActivity: Equatable {
    enum Kind: String, Equatable {
        case sudo
        case secret
        case vaultUnlock = "vault.unlock_prompt"
        case vaultSaveLogin = "vault.save_login"
        case vaultCode = "vault.code"
    }

    enum Status: Equatable {
        case pending
        case submitting
        case submitted
        case skipped
        case expired
        case error
    }

    /// The server request id (`srq-…`) the answer is addressed to.
    let requestId: String
    let sessionId: String
    let kind: Kind
    /// sudo: the (server-redacted) command that needs the password.
    var command: String = ""
    /// secret: the env var the value is stored under, and Hermes' prompt.
    var envVar: String = ""
    var prompt: String = ""
    /// vault.unlock_prompt: the password manager's name.
    var displayName: String = ""
    /// vault.save_login: the sign-in page's origin (`https://host`), which
    /// the login is saved for.
    var origin: String = ""
    /// vault.save_login and vault.code: the site, by host.
    var site: String = ""
    var status: Status = .pending
    var error: String?
    /// The profile whose chat showed the card (AppState sets it), so an
    /// answer typed after a profile switch never goes out on the new
    /// profile's connection. Empty until shown.
    var profile: String = ""

    /// Parses a server request (live frame or `open_requests` entry).
    /// Returns nil for any other method, a request without a session, or
    /// a login request without the origin it is saved for.
    static func from(requestId: String, method: String, params: [String: AnyCodable]) -> InputPromptActivity? {
        guard let kind = Kind(rawValue: method), !requestId.isEmpty else { return nil }
        let sessionId = params["session_id"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !sessionId.isEmpty else { return nil }
        func text(_ key: String) -> String {
            params[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        var activity = InputPromptActivity(requestId: requestId, sessionId: sessionId, kind: kind)
        switch kind {
        case .sudo:
            activity.command = text("command")
        case .secret:
            activity.envVar = text("env_var")
            activity.prompt = text("prompt")
        case .vaultUnlock:
            activity.displayName = text("display_name").isEmpty ? text("backend") : text("display_name")
        case .vaultSaveLogin:
            // A login is bound to the origin it is saved for; without one
            // the card could not say which site gets it. The title names
            // the origin's own host, so it can never name another site.
            activity.origin = text("origin")
            guard !activity.origin.isEmpty else { return nil }
            activity.site = URL(string: activity.origin)?.host ?? activity.origin
        case .vaultCode:
            activity.site = text("site")
        }
        return activity
    }

    /// Every input-prompt entry of a resume's `open_requests`, oldest first
    /// as the gateway lists them.
    static func pending(inOpenRequests openRequests: AnyCodable?) -> [InputPromptActivity] {
        (openRequests?.arrayValue ?? []).compactMap { entry in
            guard let object = entry.objectValue,
                  let id = object["id"]?.stringValue,
                  let method = object["method"]?.stringValue else { return nil }
            return from(requestId: id, method: method, params: object["params"]?.objectValue ?? [:])
        }
    }

    /// Transcript text for the card row. Never contains the answer.
    var title: String {
        switch kind {
        case .sudo:
            return AppLocalization.string("Hermes needs your sudo password")
        case .secret:
            return prompt.isEmpty ? AppLocalization.string("Hermes needs a secret value") : prompt
        case .vaultUnlock:
            return displayName.isEmpty
                ? AppLocalization.string("Unlock your password manager")
                : AppLocalization.string("Unlock \(displayName)")
        case .vaultSaveLogin:
            return AppLocalization.string("Save your \(site) login?")
        case .vaultCode:
            return site.isEmpty
                ? AppLocalization.string("Verification code")
                : AppLocalization.string("Verification code for \(site)")
        }
    }

    /// The `vault.save_login` answer: the JSON Hermes hands to its vault
    /// store. Nil when either part is missing, which is not an answer
    /// (Hermes reads that as declined). A password of spaces alone is
    /// missing too, as on the other cards; one containing spaces goes as
    /// typed.
    static func loginAnswer(identifier: String, password: String) -> String? {
        let identifier = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty, !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = try? JSONSerialization.data(
                  withJSONObject: ["identifier": identifier, "password": password],
                  options: [.sortedKeys]
              ) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The `vault.code` answer: the code as typed, without the spaces and
    /// dashes a site groups it with ("123 456"), as Hermes types it.
    static func codeAnswer(_ typed: String) -> String {
        typed.filter { !$0.isWhitespace && $0 != "-" }
    }

    var isAnswerable: Bool { status == .pending || status == .error }
}

// MARK: - ChatMessage

struct ChatMessage: Identifiable, Equatable {
    let id: String
    let role: MessageRole
    var content: String
    var rawContent: String?
    var timestamp: String
    var author: String?
    var reasoning: String?
    var tool: ToolActivity?
    var review: ReviewActivity?
    var clarify: ClarifyActivity?
    var approval: ApprovalActivity?
    var inputPrompt: InputPromptActivity?
    /// The connect card on a `.connection` row. Live-only, like inputPrompt.
    var connection: ConnectionActivity?
    var attachments: [Attachment]?
    var code: String?
    /// Canonical Hermes `display_kind` when the persisted row arrived with
    /// explicit synthetic-timeline projection (`model_switch`, `auto_continue`,
    /// …). Nil for ordinary rows. Normalization already reduced the row to its
    /// final display role/content; this only lets the timeline UI style the
    /// notice without re-deriving it from text.
    var displayKind: String?
    /// Hermes' durable `messages.id` for this row (`row_id` on a resume row,
    /// the numeric `id` on a REST transcript row). It is how a reaction
    /// addresses the message. Nil for a live row that hasn't been reloaded
    /// yet and for rows Conduit split off (reasoning, tool calls).
    var rowId: Int?
    /// Display-only assistant text. Even a host without durable row IDs
    /// can project a note; its source, when known, is NOT its own address.
    struct HistoryCommentary: Codable, Equatable {
        let sourceRowId: Int?
        /// The source as displayed, including opaque or positional IDs. Never a reaction address.
        var sourceTranscriptID: String? = nil
    }
    var historyCommentary: HistoryCommentary? = nil
    /// Words said on the way to more work: live, Hermes' `message.interim`;
    /// in history, a row whose tool calls came next. Fold progress notes
    /// folds them (ChatStepGroup.workFlags); everywhere else the row is a
    /// reply like any other.
    enum Aside: String, Codable {
        case live
        case beforeTool
    }
    var aside: Aside? = nil
    /// Hermes' own duration for the row's turn, in seconds (`_turnDuration`).
    var turnDuration: TimeInterval? = nil
    /// Saved commentary reads like assistant text but isn't a reply row.
    var isAssistantReply: Bool { role == .assistant && historyCommentary == nil }
    /// Tapback reactions persisted on the row, at most one per author.
    var reactions: [MessageReaction]
    /// How long a thinking step took, in seconds, when Conduit watched it
    /// stream (tool calls keep theirs on `tool`). Nil when unknown.
    var stepDuration: TimeInterval? = nil
    /// What each background agent came back with, on the notice Hermes
    /// writes when a chat's delegate agents finish (`async_delegation_complete`,
    /// issue 1553). Nil for every other row, and for a report Conduit can't
    /// read, which keeps the plain notice.
    var delegationReport: DelegationReport? = nil
    /// A message Hermes holds for the next turn (a Queue send, from this
    /// client or another): written as it's accepted, so until that turn
    /// starts, when Hermes moves it after the running turn's reply, it
    /// stands between that turn's prompt and its reply
    /// (`display_metadata._queued_prompt`, issue 2764).
    var isQueuedPrompt = false
    /// Whether a persisted user row was the operator's own submission
    /// (`display_metadata.submission_id`): true for a client's row, false
    /// for one Hermes kept without a submission, nil when the payload
    /// carried no `display_metadata` to check or the row is live. Only a
    /// false row can take a gateway DM's other writer's name
    /// (InboundDMAuthor), so missing evidence never misattributes one.
    var operatorSubmitted: Bool? = nil
    /// A queued prompt whose own turn has started (its `message.start`
    /// arrived while the row was in the transcript). Until then the row
    /// waits inside the running turn and doesn't start one (issue 3769).
    var queuedTurnStarted = false
    /// The reply of a turn that ended on an error: the row draws the error
    /// card (Turn errors). Live-only, like inputPrompt: a reload shows the
    /// words Hermes kept.
    var turnFailure: TurnFailure? = nil

    // Non-codable because it contains closures in some uses; serialization
    // is handled by the gateway, not by us. We construct these from RPC results.

    init(
        id: String,
        role: MessageRole,
        content: String,
        rawContent: String? = nil,
        timestamp: String,
        author: String? = nil,
        reasoning: String? = nil,
        tool: ToolActivity? = nil,
        review: ReviewActivity? = nil,
        clarify: ClarifyActivity? = nil,
        approval: ApprovalActivity? = nil,
        inputPrompt: InputPromptActivity? = nil,
        attachments: [Attachment]? = nil,
        code: String? = nil,
        displayKind: String? = nil,
        rowId: Int? = nil,
        reactions: [MessageReaction] = []
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.rawContent = rawContent
        self.timestamp = timestamp
        self.author = author
        self.reasoning = reasoning
        self.tool = tool
        self.review = review
        self.clarify = clarify
        self.approval = approval
        self.inputPrompt = inputPrompt
        self.attachments = attachments
        self.code = code
        self.displayKind = displayKind
        self.rowId = rowId
        self.reactions = reactions
    }

    /// The same message under another id.
    func withID(_ id: String) -> ChatMessage {
        var copy = ChatMessage(
            id: id,
            role: role,
            content: content,
            rawContent: rawContent,
            timestamp: timestamp,
            author: author,
            reasoning: reasoning,
            tool: tool,
            review: review,
            clarify: clarify,
            approval: approval,
            inputPrompt: inputPrompt,
            attachments: attachments,
            code: code,
            displayKind: displayKind,
            rowId: rowId,
            reactions: reactions
        )
        copy.historyCommentary = historyCommentary
        copy.aside = aside
        copy.turnDuration = turnDuration
        copy.stepDuration = stepDuration
        copy.connection = connection
        copy.delegationReport = delegationReport
        copy.isQueuedPrompt = isQueuedPrompt
        copy.operatorSubmitted = operatorSubmitted
        copy.queuedTurnStarted = queuedTurnStarted
        copy.turnFailure = turnFailure
        return copy
    }

    /// Hermes' `display_kind` for a mid-turn steer row, also used for the
    /// local row Conduit shows the moment a steer is accepted (issue #337).
    static let steerDisplayKind = "steer"

    /// A user message delivered into a running turn with Steer.
    var isSteer: Bool {
        role == .user && displayKind == Self.steerDisplayKind
    }

    /// A redirect's correction row: inside the running turn, not a new one.
    static let localCorrectionIDPrefix = "local-correction-"

    /// Whether this row starts a turn: the user's prompt, not a steer or a
    /// redirect's correction (they sit inside the running turn), nor a
    /// queued prompt still waiting behind it (issue 3769). A queued prompt
    /// whose turn started does: it keeps its flag, and its turn's calls are
    /// new.
    var startsATurn: Bool {
        role == .user
            && !isSteer
            && !id.hasPrefix(Self.localCorrectionIDPrefix)
            && (!isQueuedPrompt || queuedTurnStarted)
    }

    /// Where the last turn's rows begin: just after its starting row, or
    /// the first row when none starts one. A provider that numbers its calls
    /// per turn (`functions.web_search:0`) reuses ids across turns, so a
    /// tool id means one call only within a turn (#3758, issue 3765).
    static func lastTurnStart(in rows: [ChatMessage]) -> Int {
        rows.lastIndex(where: \.startsATurn).map { $0 + 1 } ?? rows.startIndex
    }

    /// Hermes' `display_kind` for the user's message of a turn the model's
    /// safety filter refused. Hermes drops the whole turn from the model's
    /// context, so the chat can't lock into refusing, and keeps this row
    /// for display only (Hermes 0.23.1 and later).
    static let contentRefusedDisplayKind = "content_refused"

    /// The user's own message of a turn the model's safety filter refused:
    /// shown greyed with a notice, never answered.
    var isContentRefused: Bool {
        role == .user && displayKind == Self.contentRefusedDisplayKind
    }
}

// MARK: - Reactions

/// One emoji reaction on a message (Hermes `MessageReaction`, persisted in
/// the row's `display_metadata.reactions`). Tapback rules: one reaction per
/// author, the same emoji again retracts it, a different one replaces it.
struct MessageReaction: Codable, Equatable, Hashable {
    static let userAuthor = "user"
    static let agentAuthor = "agent"

    /// The six reactions the picker offers, in order.
    static let tapbacks = ["👍", "👎", "❤️", "😂", "😮", "😢"]

    let emoji: String
    let author: String
    var at: Double?

    var isFromUser: Bool { author == Self.userAuthor }

    /// The reaction list after `author` picks `emoji` (nil clears), applying
    /// the same Tapback rules as Hermes' `set_message_reaction`, so the
    /// optimistic paint matches what the server will return.
    static func applying(
        _ emoji: String?,
        author: String,
        to reactions: [MessageReaction],
        at time: Double = Date().timeIntervalSince1970
    ) -> [MessageReaction] {
        let previous = reactions.first { $0.author == author }
        var result = reactions.filter { $0.author != author }
        if let emoji, !emoji.isEmpty, previous?.emoji != emoji {
            result.append(MessageReaction(emoji: emoji, author: author, at: time))
        }
        return result
    }
}

struct WorkspaceEntry: Identifiable, Equatable, Hashable {
    var name: String
    var path: String
    var isDirectory: Bool
    /// A file's size; nil for a folder, and where the listing has none
    /// (Hermes' own folder listing).
    var size: Int64? = nil
    var modified: Date? = nil

    var id: String { path }
}

struct WorkspaceFilePreview: Equatable {
    var resolvedPath: String?
    var binary: Bool
    var byteSize: Int
    var language: String
    var mimeType: String
    var text: String
    var truncated: Bool
}

struct GatewayConnector: Identifiable, Equatable {
    var id: String
    var name: String
    var state: String
    var error: String?
    var configured: Bool?
    var enabled: Bool?
}

struct GatewayDiagnostics: Equatable {
    var gatewayRunning: Bool
    var gatewayState: String?
    var version: String?
    var pid: Int?
    var connectors: [GatewayConnector]
    var logs: [String]
    var error: String?
}

struct DelegateAgentActivity: Identifiable, Equatable {
    enum Status: String, Equatable {
        case queued, running, completed, failed, interrupted

        var label: String {
            switch self {
            case .queued: return AppLocalization.string("Queued")
            case .running: return AppLocalization.string("Running")
            case .completed: return AppLocalization.string("Completed")
            case .failed: return AppLocalization.string("Failed")
            case .interrupted: return AppLocalization.string("Interrupted")
            }
        }
        var isActive: Bool { self == .queued || self == .running }
    }

    struct StreamLine: Identifiable, Equatable {
        enum Kind: String, Equatable { case progress, summary, thinking, tool }

        var id = UUID()
        var kind: Kind
        var text: String
        var isError: Bool
    }

    var id: String
    var goal: String
    var model: String?
    var status: Status
    var taskCount: Int
    var taskIndex: Int
    var currentTool: String?
    var summary: String?
    var stream: [StreamLine]
    /// True when `id` is Hermes' own `subagent_id`, so `subagent.list` can
    /// confirm whether the agent is still running (#492).
    var hasGatewayID = false
    /// The live session whose events reported this agent.
    var sessionId = ""
    var updatedAt = Date()
    /// When the agent started running, as Hermes or its first running
    /// event said; nil for a queued agent and for one whose start nobody
    /// saw (issue 1553).
    var startedAt: Date? = nil
    /// How long it ran, once it ended: Hermes' own figure when its end
    /// event carries one, else from `startedAt` to the end Conduit saw.
    var duration: TimeInterval? = nil

    /// How long the agent has run at `now`, or ran; nil when that isn't
    /// known. A start stamped by Hermes' clock never reads as negative.
    func elapsed(at now: Date) -> TimeInterval? {
        if let duration { return max(0, duration) }
        guard status.isActive, let startedAt else { return nil }
        return max(0, now.timeIntervalSince(startedAt))
    }

    /// The card ended `as` a status at `now`, its running time kept.
    func ended(as status: Status, at now: Date) -> DelegateAgentActivity {
        var ended = self
        ended.status = status
        ended.currentTool = nil
        if ended.duration == nil, let startedAt { ended.duration = max(0, now.timeIntervalSince(startedAt)) }
        return ended
    }

    /// Folds a later event for the same agent into the card: blank fields
    /// keep what earlier events said, and a finished agent stays finished
    /// when a late progress event (which carries no status) arrives.
    func merged(with update: DelegateAgentActivity) -> DelegateAgentActivity {
        var merged = update
        if merged.goal.isEmpty { merged.goal = goal }
        merged.model = update.model ?? model
        // The first end an agent reports is its end.
        if !status.isActive { merged.status = status }
        // A late spawn event doesn't send a running agent back to the queue.
        if status == .running && update.status == .queued { merged.status = .running }
        // A finished agent is no longer in any tool.
        merged.currentTool = merged.status.isActive ? update.currentTool ?? currentTool : nil
        merged.summary = update.summary ?? summary
        // The first start an agent reports is its start, and the first end
        // keeps its time; an end with no time of its own counts from it.
        merged.startedAt = startedAt ?? update.startedAt
        if !status.isActive {
            merged.duration = duration ?? update.duration
        } else if !merged.status.isActive, merged.duration == nil, let start = merged.startedAt {
            merged.duration = max(0, update.updatedAt.timeIntervalSince(start))
        }
        merged.hasGatewayID = hasGatewayID || update.hasGatewayID
        if merged.sessionId.isEmpty { merged.sessionId = sessionId }
        merged.stream = Array((stream + update.stream).suffix(20))
        return merged
    }

    /// The cards with a roster's agents among them: one the chat has no
    /// card for gets one (it was started before this chat was opened, or
    /// while the socket was down), and a card it has is left as its own
    /// events made it, except that it moves to the session the roster was
    /// read for: a card kept from before a resume would otherwise ask
    /// about, steer or stop its agent under a runtime Hermes has moved on
    /// from (issue 2206).
    /// A roster of a runtime that's no longer the chat's own (`moving`
    /// false) adds cards but moves none.
    static func adopting(
        _ agents: [DelegateAgentActivity],
        roster: [DelegateAgentActivity],
        moving: Bool = true
    ) -> [DelegateAgentActivity] {
        let listedIn = moving
            ? Dictionary(roster.map { ($0.id, $0.sessionId) }, uniquingKeysWith: { first, _ in first }) : [:]
        // Hermes' own start outranks the first event the chat happened to
        // see, which can come long after the agent started.
        let startedIn = Dictionary(roster.compactMap { row in row.startedAt.map { (row.id, $0) } },
                                   uniquingKeysWith: { first, _ in first })
        let moved = agents.map { agent -> DelegateAgentActivity in
            var moved = agent
            if moved.status.isActive, let start = startedIn[agent.id], moved.startedAt.map({ start < $0 }) ?? true {
                moved.startedAt = start
            }
            guard let session = listedIn[agent.id], !session.isEmpty, session != agent.sessionId else { return moved }
            moved.sessionId = session
            return moved
        }
        let have = Set(agents.map(\.id))
        return moved + roster.filter { !have.contains($0.id) }
    }

    /// How many of a chat's delegate agents are still queued or running.
    static func activeCount(_ agents: [DelegateAgentActivity]) -> Int {
        agents.reduce(0) { $1.status.isActive ? $0 + 1 : $0 }
    }

    /// Agents a gateway roster no longer lists have ended; their
    /// `subagent.complete` was missed (app suspended, socket reconnect).
    /// Only running cards from `sessionId` with a gateway id and no event
    /// since `cutoff` are touched. Hermes lists an agent once it starts,
    /// so queued cards are left alone.
    static func reconciled(
        _ agents: [DelegateAgentActivity],
        sessionId: String,
        liveIDs: Set<String>,
        changedBefore cutoff: Date
    ) -> [DelegateAgentActivity] {
        agents.map { agent in
            guard agent.status == .running,
                  agent.hasGatewayID,
                  agent.sessionId == sessionId,
                  agent.updatedAt < cutoff,
                  !liveIDs.contains(agent.id) else { return agent }
            // It ended some time after its last news, unseen: how long it
            // ran isn't known, so the card shows no time.
            var ended = agent.ended(as: .completed, at: cutoff)
            ended.duration = nil
            return ended
        }
    }
}

extension DelegateAgentActivity {
    /// One `subagent.list` row as a card; nil for a row without an id. The
    /// roster lists the agents Hermes still has, so a status it doesn't
    /// name reads as running.
    init?(rosterRow row: [String: AnyCodable]?, sessionId: String) {
        guard let row, let id = row["subagent_id"]?.stringValue, !id.isEmpty else { return nil }
        let named = row["status"]?.stringValue?.lowercased() ?? ""
        let status: Status = named == "pending" ? .queued
            : ["error", "timeout"].contains(named) ? .failed
            : ["cancelled", "canceled", "stopped"].contains(named) ? .interrupted
            : Status(rawValue: named) ?? .running
        self.init(
            id: id,
            goal: row["goal"]?.stringValue ?? "",
            model: row["model"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
            status: status,
            taskCount: 1,
            taskIndex: 0,
            currentTool: row["last_tool"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
            summary: nil,
            stream: [],
            hasGatewayID: true,
            sessionId: sessionId
        )
        // Hermes stamps `started_at` in epoch seconds as the agent starts.
        if status.isActive, let started = row["started_at"]?.doubleValue, started.isFinite, started > 0 {
            startedAt = Date(timeIntervalSince1970: started)
        }
    }
}

// MARK: - Session

struct SessionSummary: Identifiable, Equatable, Codable {
    let id: String
    /// The durable database identity used by `session.resume`. Hermes stream
    /// events and notifications may carry the live runtime identity instead.
    var storedSessionId: String? = nil
    var alternateIds: [String]
    var title: String
    var model: String
    var updatedLabel: String
    /// The row's activity instant in epoch seconds, when the listing carried a
    /// machine-readable one (`updatedLabel` is a FORMATTED string and cannot
    /// order anything). Restoration's "latest" fallback reads this instead of
    /// list position, which merges cached rows behind live ones and prepends a
    /// retained active-turn row.
    var lastActivityAt: TimeInterval? = nil
    var profile: String?
    var source: SessionSource
    var isActive: Bool
    var isArchived: Bool
    var messageCount: Int? = nil
    /// Hermes' shared read flag (`unread` on dashboard rows, #454): activity
    /// postdates the `last_read_at` watermark. Nil when the listing didn't
    /// carry it (the `session.list` RPC, older gateways).
    var isUnread: Bool? = nil
    /// Hermes' `last_read_at` watermark (epoch seconds). 0 means someone
    /// explicitly marked the chat unread; nil means never tracked.
    var readWatermark: Double? = nil
    /// Hermes' shared pin flag (`pinned` on dashboard rows, #555), which
    /// Desktop pins with too. Nil when the listing didn't carry it (the
    /// `session.list` RPC, hosts older than the flag).
    var isPinned: Bool? = nil
    var lineageRootId: String?
    /// Hermes' `auto_archived` stamp: the row was archived by a sweep, not
    /// by someone, and comes back by itself once it's used again. Nil when
    /// the listing didn't carry it.
    var isAutoArchived: Bool? = nil
    /// Hermes' `end_reason` for an ended row, when the listing carried one.
    var endReason: String? = nil
    /// The listing's one-line `preview` (the opening message), when the row
    /// carried one apart from its title. The V2 session list's second line.
    var preview: String? = nil
    /// Another combined dashboard's row in the Chats list (all-live stage
    /// 4b): the dashboard it was read from, through its kept connection.
    /// Nil for every row of the dashboard on screen.
    var combinedDashboardID: UUID? = nil
    /// The one other writer of a gateway direct message, from the row's
    /// `origin_json` (InboundDMAuthor): the name its inbound rows are
    /// labelled with. Nil for a group or channel, a local chat, and a row
    /// whose listing carried no origin, which are never labelled.
    var inboundDMAuthor: String? = nil
    /// Hermes gave the row no title: `title` shows its first message, which
    /// can read like any name, "Bot Chat" too (desktop#2586). Nil when it
    /// has one, and in rows saved before this.
    var isUntitled: Bool? = nil

    /// The row under a title someone gave it.
    mutating func rename(to title: String) {
        self.title = title
        isUntitled = nil
    }
}

/// A server-owned workspace from Hermes' `projects.*` capability. Projects are
/// profile-scoped and define session membership by their folders; Conduit only
/// presents that authoritative grouping and never tries to infer it locally.
struct ProjectSummary: Identifiable, Equatable, Codable {
    let id: String
    var title: String
    var primaryPath: String?
    var icon: String?
    var colorHex: String?
    var isHome: Bool
    /// A repo Hermes discovered on its own rather than a project someone
    /// created; it has no projects.db row, so it cannot be renamed or deleted.
    var isAuto: Bool = false
    var sessionCount: Int
    var previewSessions: [SessionSummary]
    /// When its newest chat was last active (Hermes' `lastActive`), for the
    /// list's Recent order; nil from a host that doesn't send it.
    var lastActive: TimeInterval? = nil
    /// Under All, the profile whose project a tap opens (the one in use's
    /// when it has it), and every listed profile with the same project, in
    /// All's order. Nil outside All (`ProjectAcrossProfiles.listing`).
    var listedProfile: String? = nil
    var listedProfiles: [String]? = nil
}

struct ProjectSessionLane: Identifiable, Equatable {
    let id: String
    var title: String
    var sessions: [SessionSummary]
    /// The folder the lane's sessions ran in (a worktree or the repo), when
    /// Hermes names one apart from the label.
    var path: String? = nil
}

struct ProjectSessionDetail: Identifiable, Equatable {
    let id: String
    var title: String
    var lanes: [ProjectSessionLane]
}

// MARK: - Cron

struct CronJob: Codable, Identifiable {
    var deliver: String?
    var enabled: Bool
    var id: String
    var lastError: String?
    var lastRunAt: String?
    var name: String?
    var nextRunAt: String?
    var noAgent: Bool?
    var prompt: String?
    var schedule: CronSchedule?
    var scheduleDisplay: String?
    var script: String?
    /// The skills loaded before the prompt runs; empty, none.
    var skills: [String]? = nil
    /// Job ids whose latest output is added to this run; "self" is
    /// continuity (the job's own previous output).
    var contextFrom: [String]? = nil
    /// A cheap monitor run first each tick; unchanged output suppresses the
    /// agent run. Mutually exclusive with `monitorURL`, and neither combines
    /// with `noAgent`.
    var monitorScript: String? = nil
    /// A URL checked first each tick, as `monitorScript` checks a script.
    var monitorURL: String? = nil
    var state: String?
    /// The job's own model and provider; empty, it runs on the profile's.
    var model: String?
    var provider: String?
    /// An endpoint of the job's own, which Hermes keeps beside its provider.
    var baseURL: String?
    /// The job's own reasoning level (`none` … `ultra`); empty, it follows
    /// the profile's.
    var reasoningEffort: String?

    enum CodingKeys: String, CodingKey {
        case deliver, enabled, id, name, prompt, script, skills, state, model, provider
        case baseURL = "base_url"
        case contextFrom = "context_from"
        case monitorScript = "monitor_script"
        case monitorURL = "monitor_url"
        case reasoningEffort = "reasoning_effort"
        case lastError = "last_error"
        case lastRunAt = "last_run_at"
        case nextRunAt = "next_run_at"
        case noAgent = "no_agent"
        case schedule
        case scheduleDisplay = "schedule_display"
    }

    var displayName: String { name ?? id }

    /// The `state` Hermes gives a one-shot job once it has run.
    static let completedState = "completed"

    /// A finished one-shot job will not run again on its own, even if the
    /// record still reads enabled.
    var isFinished: Bool { state?.lowercased() == Self.completedState }

    /// Whether the job will run on its own: enabled and not finished.
    var isActive: Bool { enabled && !isFinished }

    /// The Cron row's badge: Finished, Active or Paused.
    var statusLabel: String {
        if isFinished { return AppLocalization.string("Finished") }
        return isActive ? AppLocalization.string("Active") : AppLocalization.string("Paused")
    }
}

/// A Cron job action; the raw value is the dashboard API path segment.
enum CronJobAction: String {
    case pause, resume, trigger
}

/// Hermes' parsed schedule: `cron` carries `expr`, `interval` its
/// `minutes`, `once` its `run_at`; `display` is Hermes' own wording (for a
/// cron job, the expression itself).
struct CronSchedule: Codable {
    var display: String?
    var expr: String?
    var kind: String?
    var minutes: Int?
    var runAt: String?

    enum CodingKeys: String, CodingKey {
        case display, expr, kind, minutes
        case runAt = "run_at"
    }

    init(display: String? = nil, expr: String? = nil, kind: String? = nil, minutes: Int? = nil, runAt: String? = nil) {
        self.display = display
        self.expr = expr
        self.kind = kind
        self.minutes = minutes
        self.runAt = runAt
    }

    /// Lenient: a field of an unexpected type is dropped rather than
    /// dropping the whole job from the list.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        display = try? container.decodeIfPresent(String.self, forKey: .display)
        expr = try? container.decodeIfPresent(String.self, forKey: .expr)
        kind = try? container.decodeIfPresent(String.self, forKey: .kind)
        minutes = (try? container.decodeIfPresent(Int.self, forKey: .minutes))
            ?? (try? container.decodeIfPresent(Double.self, forKey: .minutes)).flatMap { Int(exactly: $0.rounded()) }
        runAt = try? container.decodeIfPresent(String.self, forKey: .runAt)
    }
}

struct CronRun: Codable, Identifiable {
    var id: String
    var lastActive: Int?
    var model: String?
    var preview: String?
    var profile: String?
    var startedAt: Int?
    var title: String?
    /// The job the gateway says ran it (`job_id` or `cron_job_id`), when it says.
    var jobID: String?
    /// What kind of run Hermes says this is: `cron` for an agent run, a
    /// session; `cron_output` for a fire with no session, only its output
    /// document (a script job's every run). Nil when the row doesn't say.
    var source: String?
    /// The scheduler's execution this run is (`cron_execution_id`), when the
    /// row says: how its push outcome names it.
    var executionID: String?
    /// What the run's notification came to, from the notifier plugin's
    /// record (notifier issue 1490); nil when it has none for the run.
    var pushOutcome: CronPushOutcome?

    enum CodingKeys: String, CodingKey {
        case id, model, preview, profile, source
        case executionID = "cron_execution_id"
        case lastActive = "last_active"
        case startedAt = "started_at"
        case title
        case jobID = "job_id"
        case cronJobID = "cron_job_id"
    }

    init(id: String, lastActive: Int?, model: String?, preview: String?, profile: String?, startedAt: Int?, title: String?, jobID: String? = nil, source: String? = nil, executionID: String? = nil, pushOutcome: CronPushOutcome? = nil) {
        self.id = id
        self.lastActive = lastActive
        self.model = model
        self.preview = preview
        self.profile = profile
        self.startedAt = startedAt
        self.title = title
        self.jobID = jobID
        self.source = source
        self.executionID = executionID
        self.pushOutcome = pushOutcome
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        // Lenient past the id: Hermes writes its epochs as floats
        // (1795700095.023133), and one odd field shouldn't cost the run its
        // decode (#3373).
        lastActive = Self.epoch(container, .lastActive)
        model = try? container.decodeIfPresent(String.self, forKey: .model)
        preview = try? container.decodeIfPresent(String.self, forKey: .preview)
        profile = try? container.decodeIfPresent(String.self, forKey: .profile)
        startedAt = Self.epoch(container, .startedAt)
        title = try? container.decodeIfPresent(String.self, forKey: .title)
        // The first that names a job: an empty or non-string one doesn't.
        jobID = [CodingKeys.jobID, .cronJobID].lazy
            .compactMap { try? container.decodeIfPresent(String.self, forKey: $0) }
            .first { !$0.isEmpty }
        source = try? container.decodeIfPresent(String.self, forKey: .source)
        executionID = (try? container.decodeIfPresent(String.self, forKey: .executionID)).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether the run has a chat to open (issue 3455): an agent run
    /// (`source` "cron"), or a row that doesn't say. A `cron_output` row is
    /// a fire with no session, so opening its id only fails with "session
    /// not found"; it shows its output instead. A source this app doesn't
    /// know is no chat either, so a new kind of row never becomes a tap that
    /// fails.
    var opensChat: Bool {
        guard let source = source?.trimmingCharacters(in: .whitespacesAndNewlines), !source.isEmpty else { return true }
        return source == "cron"
    }

    /// An epoch in whole seconds: an integer, or a float truncated.
    private static func epoch(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Int? {
        if let whole = try? container.decodeIfPresent(Int.self, forKey: key) { return whole }
        return (try? container.decodeIfPresent(Double.self, forKey: key))
            .flatMap { Int(exactly: $0.rounded(.towardZero)) }
    }

    /// When the run happened, for its Run history row: the last activity, or
    /// the start when that's all there is, as a local date and time. Empty
    /// when neither is known. A millisecond epoch is read as one.
    func timeLabel(locale: Locale = AppLocalization.formattingLocale) -> String {
        guard let raw = lastActive ?? startedAt, raw > 0 else { return "" }
        let seconds = raw > 10_000_000_000 ? raw / 1000 : raw
        return Date(timeIntervalSince1970: TimeInterval(seconds))
            .formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
    }

    /// The run's name: its title, else its preview, else its id. A blank one
    /// is no name.
    var displayName: String {
        [title, preview].lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? id
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(lastActive, forKey: .lastActive)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(preview, forKey: .preview)
        try container.encodeIfPresent(profile, forKey: .profile)
        try container.encodeIfPresent(startedAt, forKey: .startedAt)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(jobID, forKey: .jobID)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encodeIfPresent(executionID, forKey: .executionID)
    }

    /// Whether this is a run of the job (#1707): the job the gateway names,
    /// else Hermes' run session id, `cron_<job id>_<YYYYMMDD>_<HHMMSS>` (the
    /// only form Hermes writes, cron/scheduler.py). A run
    /// that says neither is no job's, so a list of every job's runs never
    /// lends one to a job that didn't make it.
    func isRun(ofJob job: String) -> Bool {
        if let jobID, !jobID.isEmpty { return jobID == job }
        let prefix = "cron_\(job)_"
        guard !job.isEmpty, id.hasPrefix(prefix) else { return false }
        let stamp = id.dropFirst(prefix.count).split(separator: "_", omittingEmptySubsequences: false)
        return stamp.map(\.count) == [8, 6] && stamp.allSatisfy { part in part.allSatisfy { $0.isASCII && $0.isNumber } }
    }
}

// MARK: - Connection

struct HermesConnection: Codable, Equatable {
    var baseUrl: String
    var ticket: String
}

// MARK: - Turn and composer state

/// The composer is driven by the gateway's authoritative session state, not by
/// the last locally received stream event. This is what makes a foreground,
/// reconnect, or relaunch safe while a turn is in flight.
enum TurnState: Equatable {
    case synchronizing
    case idle
    case running
    case reconnecting
    case unsupportedGateway

    var acceptsComposerActions: Bool {
        self == .idle || self == .running
    }

    var isRunning: Bool {
        self == .running
    }

    /// Being read back after a foreground or a reconnect: it settles on
    /// idle or running on its own.
    var isResyncing: Bool {
        self == .synchronizing || self == .reconnecting
    }

    /// Running, or still being read back (a sync, a reconnect), so a reply
    /// may be running: a chat call's seed leaves the running turn off.
    var mayBeRunning: Bool {
        self == .running || self == .synchronizing || self == .reconnecting
    }

    static func fromGatewayRunning(_ running: Bool?) -> TurnState {
        guard let running else { return .unsupportedGateway }
        return running ? .running : .idle
    }

    /// `filesInterrupt`: this Hermes lets a message with files stop the
    /// reply (`HermesClient.interruptibleAdmission`).
    func composerAction(
        hasText: Bool, hasAttachments: Bool, busyInputMode: BusyInputMode, filesInterrupt: Bool = false
    ) -> ComposerAction {
        switch self {
        case .synchronizing, .reconnecting, .unsupportedGateway:
            return .unavailable
        case .idle:
            return hasText || hasAttachments ? .send : .unavailable
        case .running:
            // Attachments go as Queue (#1146), or stop the reply with
            // Interrupt: Hermes' steer takes text alone, and on `hermes
            // dashboard` a busy prompt.submit carrying staged images
            // always queues them as their own turn, whatever the mode.
            if hasAttachments { return filesInterrupt && busyInputMode == .interrupt ? .interrupt : .queue }
            guard hasText else { return .stop }
            return busyInputMode.composerAction
        }
    }
}

/// A control that only a resync turns off (every return to the app has
/// one) keeps its look through a resync shorter than `duration`, then
/// dims; a tap meanwhile does nothing. Without it the composer's controls
/// blinked on each return. The chat's call button holds a tap instead
/// (`ResyncHeldTap`), so it keeps its look for `heldTapLimit`.
enum ResyncGrace {
    static let duration: Duration = .milliseconds(500)
    /// How long a control that holds a tap through a resync keeps its look
    /// and the tap: past it the link is slow, and a call starting by itself
    /// that much later would surprise.
    static let heldTapLimit: Duration = .seconds(10)

    /// Off only until the chat has been read back.
    static func waits(canAct: Bool, canActOnceSynced: Bool) -> Bool {
        !canAct && canActOnceSynced
    }

    static func looksAvailable(canAct: Bool, canActOnceSynced: Bool, outlastedGrace: Bool) -> Bool {
        canAct || (waits(canAct: canAct, canActOnceSynced: canActOnceSynced) && !outlastedGrace)
    }
}

/// A tap on the chat's call button while the chat is read back (a return
/// to the app, a reconnect): the call starts once the chat is ready, in the
/// chat it was tapped in. A move to another chat meanwhile, or a resync
/// past `ResyncGrace.heldTapLimit`, drops it.
struct ResyncHeldTap: Equatable {
    /// `AppState.chatNavigationGeneration` at the tap: the user's own moves.
    let navigation: UInt64
    /// The chat on screen at the tap, by its durable draft key.
    let chat: ComposerDraftKey
    var at: ContinuousClock.Instant = .now

    /// Whether the tap still starts the call, now that the button can act:
    /// in the same chat, within `ResyncGrace.heldTapLimit` of the tap.
    /// `sameChat`: the chat's key under the stored id the read back
    /// established is still its chat (`AppState.composerDraftKeysAreSameChat`).
    func fires(
        navigation: UInt64, chat: ComposerDraftKey, now: ContinuousClock.Instant = .now,
        sameChat: (ComposerDraftKey, ComposerDraftKey) -> Bool = (==)
    ) -> Bool {
        isFor(navigation: navigation, chat: chat, sameChat: sameChat) && now - at < ResyncGrace.heldTapLimit
    }

    /// Whether it was made on the screen as it is: a tap on another chat's
    /// button replaces it.
    func isFor(
        navigation: UInt64, chat: ComposerDraftKey,
        sameChat: (ComposerDraftKey, ComposerDraftKey) -> Bool = (==)
    ) -> Bool {
        self.navigation == navigation && sameChat(self.chat, chat)
    }
}

enum ComposerAction: Equatable {
    case unavailable
    case send
    case stop
    case steer
    case interrupt
    /// Waits as the next message until the running turn finishes.
    case queue
}

/// What a long-press on the composer's action button offers for this
/// message only; a plain tap keeps the action it shows (#816, #817, #842,
/// #962).
enum ComposerSendChoice: String, CaseIterable, Identifiable {
    case steer
    case interrupt
    case queue
    /// `/background`: a separate agent takes the message.
    case background
    /// `/btw`: a side question over a snapshot of the chat.
    case btw

    var id: String { rawValue }

    /// The busy mode this choice stands for, if it is one.
    var busyInputMode: BusyInputMode? {
        switch self {
        case .steer: return .steer
        case .interrupt: return .interrupt
        case .queue: return .queue
        case .background, .btw: return nil
        }
    }

    var title: String {
        switch self {
        case .steer, .interrupt, .queue: return busyInputMode?.title ?? ""
        case .background: return AppLocalization.string("Background")
        case .btw: return AppLocalization.string("Side question")
        }
    }

    var symbol: String {
        switch self {
        case .steer, .interrupt, .queue: return busyInputMode?.symbol ?? ""
        case .background: return "square.stack.3d.up"
        case .btw: return "bubble.left.and.text.bubble.right"
        }
    }

    /// The slash command a side-agent choice sends the message as.
    var slashCommand: String? {
        switch self {
        case .background: return "background"
        case .btw: return "btw"
        case .steer, .interrupt, .queue: return nil
        }
    }

    /// The other ways to send a typed message, in menu order. While Hermes
    /// works: the busy modes the tap doesn't use, then the side agents.
    /// While idle: the side agents. Attachments take Queue, and Interrupt
    /// where Hermes can (`filesInterrupt`), so only the one of those two the
    /// tap doesn't use. None for a slash command (it runs as typed).
    static func choices(
        for action: ComposerAction, hasAttachments: Bool, isSlashCommand: Bool, filesInterrupt: Bool = false
    ) -> [ComposerSendChoice] {
        guard !isSlashCommand else { return [] }
        if hasAttachments {
            guard filesInterrupt else { return [] }
            return action == .interrupt ? [.queue] : action == .queue ? [.interrupt] : []
        }
        switch action {
        case .send:
            return [.background, .btw]
        case .steer, .interrupt, .queue:
            let busyModes: [ComposerSendChoice] = [.steer, .queue, .interrupt]
            return busyModes.filter { $0.busyInputMode?.composerAction != action } + [.background, .btw]
        case .stop, .unavailable:
            return []
        }
    }
}

/// Profile-scoped Hermes setting (`display.busy_input_mode`).
enum BusyInputMode: String, CaseIterable, Codable, Identifiable {
    case steer
    case interrupt
    /// The message waits and goes as the next turn once the running one
    /// finishes (#842). Held on the phone, so it works on any Hermes.
    case queue

    var id: String { rawValue }

    var title: String {
        switch self {
        case .steer: return AppLocalization.string("Steer")
        case .interrupt: return AppLocalization.string("Interrupt")
        case .queue: return AppLocalization.string("Queue")
        }
    }

    /// The composer action a typed message takes in this mode.
    var composerAction: ComposerAction {
        switch self {
        case .steer: return .steer
        case .interrupt: return .interrupt
        case .queue: return .queue
        }
    }

    /// The composer button and settings glyph for this mode (issue #337).
    /// Steer avoids the branching arrow, which reads as "fork"/"branch
    /// session"; Interrupt avoids the U-turn arrow, which reads as "undo".
    var symbol: String {
        switch self {
        case .steer: return "steeringwheel"
        case .interrupt: return "hand.raised.fill"
        case .queue: return "text.line.last.and.arrowtriangle.forward"
        }
    }

    /// Unset or unknown is interrupt, as Hermes reads it.
    static func fromGatewayValue(_ value: String?) -> BusyInputMode {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case BusyInputMode.steer.rawValue: return .steer
        case BusyInputMode.queue.rawValue: return .queue
        default: return .interrupt
        }
    }
}

/// Display preferences are owned by the active Hermes profile, not this
/// device. Keeping them together ensures chat and Settings render the same
/// source of truth after a profile switch or reconnect.
struct ProfileDisplayPreferences: Equatable, Codable {
    var showReasoning = true
    /// `display.conduit_thinking_on_request` isn't false: with thinking
    /// hidden, a run's menu and its reply's ⋯ still offer Show thinking
    /// (ReasoningDisplayMode).
    var thinkingOnRequest = true
    var showToolProgress = true
    var expandToolsByDefault = false
    /// `display.memory_notifications` isn't "off": the self-improvement
    /// review rows draw, the ones a chat already has included.
    var showReviews = true
    /// `display.conduit_open_running_steps` isn't false: the run of steps
    /// Hermes is working on opens by itself (ToolCardsOpenMode).
    var openRunningSteps = true
    /// `display.conduit_open_thinking`: whether a thought's text opens
    /// before the reader picks (ThinkingOpenMode).
    var openThinking = ThinkingOpenMode.never
    /// `display.conduit_running_scope`: what While running opened folds when
    /// the next step starts (One step at a time) or when the reply is done
    /// (Whole turn). Conduit's own key; unset is whole turn.
    var runningScope = RunningScope.turn
    /// `display.conduit_fold_progress_notes`: a turn's progress notes fold
    /// with its steps behind one worked row. Conduit's own key; unset is off.
    var foldsProgressNotes = false
    /// `display.conduit_proactive_boards`: Hermes draws a board proactively
    /// when a visual materially improves understanding, even without an
    /// explicit request. Conduit's own key; unset is off.
    var proactiveBoards = false
    /// `display.conduit_read_whole_replies`: VoiceOver (a screen reader on a
    /// computer) says a finished reply whole, or only that it's ready.
    /// Conduit's own key; unset is whole.
    var readsWholeReplies = true

    static let wholeRepliesConfigName = "conduit_read_whole_replies"
    /// The settings row's key, the config value itself.
    static let wholeRepliesConfigKey = "display.\(wholeRepliesConfigName)"
    static let foldNotesConfigName = "conduit_fold_progress_notes"
    /// The settings row's key, the config value itself.
    static let foldNotesConfigKey = "display.\(foldNotesConfigName)"
    static let proactiveBoardsConfigName = "conduit_proactive_boards"
    /// The settings row's key, the config value itself.
    static let proactiveBoardsConfigKey = "display.\(proactiveBoardsConfigName)"

    /// Hermes' reading of `display.memory_notifications`: a YAML bool is
    /// on or off, anything else but "off" (unset, "default", "verbose")
    /// shows them.
    static func showsReviews(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        guard let string = value as? String else { return true }
        return string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "off"
    }

    var reasoningMode: ReasoningDisplayMode {
        ReasoningDisplayMode(showReasoning: showReasoning, onRequest: thinkingOnRequest)
    }

    /// Thinking is hidden and Show thinking is offered.
    var offersShowThinking: Bool { reasoningMode == .onRequest }

    var toolCardsOpenMode: ToolCardsOpenMode {
        ToolCardsOpenMode(expandTools: expandToolsByDefault, openRunning: openRunningSteps)
    }

    /// Whether a run of steps opens before the reader picks: a live one
    /// unless Open tool cards is When I open them, every one when Always.
    /// A run that shows a thought also opens when Open thinking opens that
    /// thought, so the thinking shows while its tool cards keep their own
    /// rule (issue 4257).
    func opensStepRun(live: Bool, showsThoughts: Bool = false) -> Bool {
        (live && openRunningSteps) || expandToolsByDefault || (showsThoughts && opensThought(live: live))
    }

    /// Whether a thought's text opens before the reader picks: Always, or
    /// While running while its turn is still going. The run itself stays
    /// open for the turn; the cards follow While running's scope.
    func opensThought(live: Bool) -> Bool {
        openThinking == .always || (live && openThinking == .running)
    }

    /// Whether a thought's card opens before the reader picks while its turn
    /// runs: with While running's One step at a time, only while it is the
    /// step Hermes is on.
    func opensThoughtCard(live: Bool, active: Bool) -> Bool {
        openThinking == .always || (live && openThinking == .running && (runningScope == .turn || active))
    }

    /// Whether a tool card's details open before the reader picks: Always, or
    /// with While running's One step at a time while it is the step Hermes is
    /// on.
    func opensToolCard(live: Bool, active: Bool) -> Bool {
        expandToolsByDefault || (live && openRunningSteps && runningScope == .step && active)
    }
}

extension ProfileDisplayPreferences {
    /// A profile's `display` config as Hermes keeps it (an extension, so
    /// the memberwise initializer stays).
    init(display: [String: Any]) {
        let reasoning = ReasoningDisplayMode(display: display)
        self.init(
            showReasoning: reasoning == .show,
            thinkingOnRequest: reasoning != .off,
            showToolProgress: display["tool_progress"] as? String != "off",
            expandToolsByDefault: display["expand_tools"] as? Bool ?? false,
            showReviews: Self.showsReviews(display["memory_notifications"]),
            openRunningSteps: display[ToolCardsOpenMode.openRunningConfigKey] as? Bool ?? true,
            openThinking: ThinkingOpenMode(configValue: display[ThinkingOpenMode.configName]),
            runningScope: RunningScope(configValue: display[RunningScope.configName]),
            foldsProgressNotes: display[Self.foldNotesConfigName] as? Bool ?? false,
            proactiveBoards: display[Self.proactiveBoardsConfigName] as? Bool ?? false,
            readsWholeReplies: display[Self.wholeRepliesConfigName] as? Bool ?? true
        )
    }

    private enum CodingKeys: String, CodingKey {
        case showReasoning, thinkingOnRequest, showToolProgress, expandToolsByDefault, showReviews, openRunningSteps, openThinking, runningScope, foldsProgressNotes, proactiveBoards, readsWholeReplies
    }

    /// Kept on the device: a field an older Conduit didn't keep takes its
    /// default, so the rest still hold.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ProfileDisplayPreferences()
        self.init(
            showReasoning: try container.decodeIfPresent(Bool.self, forKey: .showReasoning) ?? defaults.showReasoning,
            thinkingOnRequest: try container.decodeIfPresent(Bool.self, forKey: .thinkingOnRequest) ?? defaults.thinkingOnRequest,
            showToolProgress: try container.decodeIfPresent(Bool.self, forKey: .showToolProgress) ?? defaults.showToolProgress,
            expandToolsByDefault: try container.decodeIfPresent(Bool.self, forKey: .expandToolsByDefault) ?? defaults.expandToolsByDefault,
            showReviews: try container.decodeIfPresent(Bool.self, forKey: .showReviews) ?? defaults.showReviews,
            openRunningSteps: try container.decodeIfPresent(Bool.self, forKey: .openRunningSteps) ?? defaults.openRunningSteps,
            openThinking: ThinkingOpenMode(configValue: try container.decodeIfPresent(String.self, forKey: .openThinking)),
            runningScope: RunningScope(configValue: try container.decodeIfPresent(String.self, forKey: .runningScope)),
            foldsProgressNotes: try container.decodeIfPresent(Bool.self, forKey: .foldsProgressNotes) ?? defaults.foldsProgressNotes,
            proactiveBoards: try container.decodeIfPresent(Bool.self, forKey: .proactiveBoards) ?? defaults.proactiveBoards,
            readsWholeReplies: try container.decodeIfPresent(Bool.self, forKey: .readsWholeReplies) ?? defaults.readsWholeReplies
        )
    }
}

/// Settings > Chat's Open thinking (issue 4257): whether Hermes' thoughts
/// open by themselves, apart from tool cards. Hermes has no key for it, so
/// it is Conduit's own `display.conduit_open_thinking`; unset or unknown is
/// When I open them, as every thought started folded before the choice.
enum ThinkingOpenMode: String, CaseIterable, Codable {
    case always
    case running
    case never

    static let configName = "conduit_open_thinking"
    /// The settings row's key, the config value itself.
    static let configKey = "display.\(configName)"

    init(configValue: Any?) {
        let text = (configValue as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = text.flatMap(Self.init(rawValue:)) ?? .never
    }
}

/// Settings > Chat's While running: whether what While running opened
/// folds when the next step starts (One step at a time) or when the reply
/// is done (Whole turn). Conduit's own `display.conduit_running_scope`;
/// unset or unknown is Whole turn, as before the choice.
enum RunningScope: String, CaseIterable, Codable {
    case step
    case turn

    static let configName = "conduit_running_scope"
    /// The settings row's key, the config value itself.
    static let configKey = "display.\(configName)"

    init(configValue: Any?) {
        let text = (configValue as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = text.flatMap(Self.init(rawValue:)) ?? .turn
    }
}

/// Settings > Chat's Open tool cards. Hermes' own `display.expand_tools`
/// stays a switch other clients read, so Always is that switch on, and
/// Conduit's `display.conduit_open_running_steps` tells While running (the
/// run Hermes is working on opens, then folds) from When I open them while
/// it is off. Unset reads as While running, as before the choice (issue
/// desktop#1114).
enum ToolCardsOpenMode: String, CaseIterable {
    case always
    case running
    case never

    /// The settings row's own key: no config value of that name is kept.
    static let settingKey = "conduit.tool_cards_open"
    static let openRunningConfigKey = "conduit_open_running_steps"

    init(expandTools: Bool, openRunning: Bool) {
        self = expandTools ? .always : (openRunning ? .running : .never)
    }

    /// Read from the profile's `display` block, Hermes' defaults applied.
    init(display: [String: Any]) {
        self.init(
            expandTools: display["expand_tools"] as? Bool ?? false,
            openRunning: display[Self.openRunningConfigKey] as? Bool ?? true
        )
    }

    /// Written into the `display` block. Always leaves Conduit's own key as
    /// it is, so leaving Always goes back to the last of the two.
    func write(into display: inout [String: Any]) {
        display["expand_tools"] = self == .always
        if self != .always { display[Self.openRunningConfigKey] = self == .running }
    }
}

/// The Thinking choice in Settings > Chat. Hermes' own `display.show_reasoning`
/// stays a switch other clients read too, so Show is that switch on, and
/// Conduit's `display.conduit_thinking_on_request` tells On request from Off
/// while it is off. Unset reads as On request, so an install that had the
/// switch off keeps its Show thinking menus.
enum ReasoningDisplayMode: String, CaseIterable {
    case show
    case onRequest = "on_request"
    case off

    /// The settings row's own key: no config value of that name is kept.
    static let settingKey = "conduit.reasoning_display"
    static let onRequestConfigKey = "conduit_thinking_on_request"

    init(showReasoning: Bool, onRequest: Bool) {
        self = showReasoning ? .show : (onRequest ? .onRequest : .off)
    }

    /// Read from the profile's `display` block, Hermes' defaults applied.
    init(display: [String: Any]) {
        self.init(
            showReasoning: display["show_reasoning"] as? Bool ?? true,
            onRequest: display[Self.onRequestConfigKey] as? Bool ?? true
        )
    }

    /// Written into the `display` block. Show leaves Conduit's own key as
    /// it is, so turning Show off again goes back to the last of the two.
    func write(into display: inout [String: Any]) {
        display["show_reasoning"] = self == .show
        if self != .show { display[Self.onRequestConfigKey] = self == .onRequest }
    }
}

/// The small set of value types used by Hermes' profile configuration. The
/// settings UI intentionally keeps this distinct from arbitrary dashboard JSON
/// so local controls stay type-safe while AppState owns serialization.
enum ProfileSettingValue: Equatable {
    case bool(Bool)
    case text(String)
    case number(Double)
    /// A list of plain strings, such as `command_allowlist`.
    case list([String])

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var textValue: String? {
        switch self {
        case .text(let value): return value
        case .number(let value): return Self.numberText(value)
        case .bool(let value): return value ? "true" : "false"
        case .list(let value): return value.joined(separator: "\n")
        }
    }

    var listValue: [String]? {
        if case .list(let value) = self { return value }
        return nil
    }

    /// Whole numbers read "300", not "300.0": most Hermes number settings
    /// are counts, seconds, or characters.
    static func numberText(_ value: Double) -> String {
        value.rounded() == value && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }

    /// What someone typed in a number field. The decimal pad shows a comma in
    /// locales like fr-CA, so "0,8" reads as 0.8 as well as "0.8"; spaces
    /// around the number are ignored. "nan" and "inf" (or an overflow) are
    /// refused: the config goes out as JSON, which has neither, and
    /// JSONSerialization raises on them.
    static func parseNumber(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let value: Double?
        if let plain = Double(trimmed) {
            value = plain
        } else {
            guard !trimmed.contains("."), trimmed.filter({ $0 == "," }).count == 1 else { return nil }
            value = Double(trimmed.replacingOccurrences(of: ",", with: "."))
        }
        guard let value, value.isFinite else { return nil }
        return value
    }
}

/// The gateway's `GET /api/config/schema`: every config key it knows, by dot
/// path, with its type and any fixed choices. Hermes Desktop builds its
/// settings pages from it; Conduit uses it to hide settings an older Hermes
/// doesn't have and to fill in choices Hermes discovers at runtime.
struct ProfileConfigSchema: Equatable {
    struct Field: Equatable {
        /// "boolean", "number", "string", "list", "object" or "select".
        var type: String
        var options: [String] = []
    }

    var fields: [String: Field] = [:]

    var isEmpty: Bool { fields.isEmpty }

    init(fields: [String: Field] = [:]) {
        self.fields = fields
    }

    init(json: [String: Any]) {
        let raw = json["fields"] as? [String: Any] ?? [:]
        var fields: [String: Field] = [:]
        for (key, value) in raw {
            guard let entry = value as? [String: Any] else { continue }
            let options = (entry["options"] as? [Any] ?? []).compactMap { $0 as? String }
            fields[key] = Field(type: entry["type"] as? String ?? "string", options: options)
        }
        self.fields = fields
    }

    subscript(key: String) -> Field? { fields[key] }
}

/// A fallback list that may follow another one: the subagents'
/// (`delegation.fallback_providers`) follow the chat's while unset (null);
/// an empty list of their own turns fallback off.
struct ProfileFallbackChain: Equatable {
    var inherits = false
    var entries: [ProfileFallbackModel] = []

    init(inherits: Bool = false, entries: [ProfileFallbackModel] = []) {
        self.inherits = inherits
        self.entries = entries
    }

    /// The subagents' chain in a profile's config.
    init(delegationIn config: [String: Any]) {
        let value = (config["delegation"] as? [String: Any])?["fallback_providers"]
        self.init(inherits: value == nil || value is NSNull, entries: ProfileFallbackModel.list(from: value))
    }
}

/// One `fallback_providers` entry: the model Hermes tries when the default
/// fails. Entries can carry hand-written routing (`base_url`, `key_env`,
/// `api_mode`…); `extras` keeps it so a save never drops it.
struct ProfileFallbackModel: Equatable, Identifiable {
    /// Entries are equal by what they say; the id only keys a list row.
    @EqualityIgnored var id = UUID()
    var provider: String
    var model: String
    var extras: [String: AnyCodable] = [:]

    /// Reads the raw config value: a list of `{provider, model, …}` objects,
    /// or legacy "provider/model" strings.
    static func list(from value: Any?) -> [ProfileFallbackModel] {
        guard let items = value as? [Any] else { return [] }
        return items.compactMap { item in
            if let object = item as? [String: Any] {
                var extras = object.mapValues(AnyCodable.init(jsonObject:))
                extras["provider"] = nil
                extras["model"] = nil
                return ProfileFallbackModel(
                    provider: object["provider"] as? String ?? "",
                    model: object["model"] as? String ?? "",
                    extras: extras
                )
            }
            if let text = item as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                guard let slash = trimmed.firstIndex(of: "/"), slash != trimmed.startIndex else {
                    return ProfileFallbackModel(provider: "", model: trimmed)
                }
                return ProfileFallbackModel(
                    provider: String(trimmed[..<slash]),
                    model: String(trimmed[trimmed.index(after: slash)...])
                )
            }
            return nil
        }
    }

    var jsonObject: [String: Any] {
        var object = extras.mapValues(\.anyValue)
        object["provider"] = provider
        object["model"] = model
        return object
    }

    var isComplete: Bool {
        !provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct ProfileModelDefaults: Equatable {
    var providers: [ProviderInfo]
    var model: String
    var provider: String
    var reasoning: String

    /// The picker selection for the saved default. The saved provider can be
    /// spelled differently from the row slug (display name, `custom:<key>`,
    /// or `auto`), so match like Hermes Desktop and then fall back to the row
    /// Hermes marks current or the only row listing the saved model. A saved
    /// default no row vouches for is shown as saved, never swapped for the
    /// first row: Desktop keeps it the same way, and Save would otherwise pin
    /// the first provider's first model. The first row is used only when
    /// nothing is saved. A saved model missing from its row's list is kept.
    var selection: (provider: String, model: String) {
        if let row = providers.first(where: { $0.matches(provider) })
            ?? providers.first(where: \.isCurrent)
            ?? uniqueRow(listing: model) {
            return (row.name, model.isEmpty ? row.models.first?.id ?? "" : model)
        }
        guard ProviderInfo.normalized(provider).isEmpty, ProviderInfo.normalized(model).isEmpty, let row = providers.first else { return (provider, model) }
        return (row.name, row.models.first?.id ?? "")
    }

    /// The delegate picker selection for saved `delegation.provider` and
    /// `delegation.model`. Empty values mean "inherit from the chat" and stay
    /// empty; Hermes accepts a model with an inherited provider, so the model
    /// is kept even then. A saved provider resolves to its row like
    /// `selection`, and an unknown provider or unlisted model is kept as
    /// saved rather than replaced by the first catalog entry.
    func delegateSelection(provider savedProvider: String, model savedModel: String) -> (provider: String, model: String) {
        guard !ProviderInfo.normalized(savedProvider).isEmpty else { return ("", savedModel) }
        let row = providers.first(where: { $0.matches(savedProvider) })
        return (row?.name ?? savedProvider, savedModel)
    }

    /// Whether the saved main model offers Ultrafast, which Hermes' config
    /// schema leaves out of the Fast mode choices (Desktop adds it the same
    /// way, from the catalog row's capabilities).
    var mainModelOffersUltrafast: Bool {
        let (rowName, model) = selection
        return providers.first { $0.matches(rowName) }?.offersUltrafast(model) ?? false
    }

    private func uniqueRow(listing model: String) -> ProviderInfo? {
        guard !model.isEmpty else { return nil }
        let rows = providers.filter { $0.models.contains(where: { $0.id == model }) }
        return rows.count == 1 ? rows[0] : nil
    }
}

/// Device-local model picker filtering. It mirrors the React client's
/// preference store and deliberately does not change Hermes configuration.
struct ModelVisibility: Codable, Equatable {
    var hiddenProviders: [String] = []
    var hiddenModels: [String] = []
}

struct ProfileConfigOptions: Equatable {
    var personalities: [String] = []
    var memoryProviders: [String] = []
    /// Hermes' built-in engine is "compressor" (its config default); a
    /// plugin engine goes by its own name. "default" isn't an engine: Hermes
    /// logs it as not found and falls back to the compressor.
    var contextEngines: [String] = ["compressor"]
}

// MARK: - Theme

enum ThemePreference: String, Codable {
    case dark, light, system

    var colorScheme: ColorScheme? {
        switch self {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }
}

// MARK: - Runtime State

struct RuntimeState: Equatable {
    var connected: Bool = false
    var contextPercent: Double = 0
    var contextUsed: Int = 0
    var contextMax: Int = 0
    /// The context shown is the plugin's baseline for a chat Hermes
    /// hasn't counted yet, so Hermes' first reading replaces it.
    var contextIsBaseline: Bool = false
    /// Until when the open chat's prompt cache is warm (epoch seconds, 0
    /// cold); nil while unknown (PromptCache.swift).
    var promptCacheWarmUntil: Double? = nil
    var cwd: String = ""
    var fast: Bool = false
    /// The tier behind `fast`: "priority", "ultrafast", "auto", "cold", or
    /// empty for normal. Empty on gateways that only report `fast`.
    var serviceTier: String = ""
    var model: String = ""
    var provider: String = ""
    var reasoningEffort: String = ""
    /// Last-known profile-wide approval mode ("manual", "smart", "off").
    /// When "off", Hermes auto-approves globally and no per-session YOLO toggle
    /// can require approvals; the indicator reflects that effective state.
    var approvalsMode: String? = nil
    var yolo: Bool = false
}

/// Hermes' approval mode (`approvals.mode`), profile-wide: Manual asks
/// before every action that needs approval, Smart lets Hermes judge the risk
/// and ask when it's warranted, Off runs without asking. A chat's own YOLO
/// (`/yolo`) runs it as Off whatever the profile says.
enum ApprovalMode: String, CaseIterable, Identifiable {
    case manual, smart, off

    var id: String { rawValue }

    /// The mode Hermes reports, or nil when it reports none (an older
    /// Hermes) or one this app doesn't know.
    init?(reported: String?) {
        guard let raw = reported?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let mode = ApprovalMode(rawValue: raw) else { return nil }
        self = mode
    }

    /// The mode a chat runs under: Off while its YOLO is on, else the
    /// profile's. Nil when neither is known, so the chip shows no mark.
    static func effective(reported: String?, yolo: Bool) -> ApprovalMode? {
        yolo ? .off : ApprovalMode(reported: reported)
    }

    var title: String {
        switch self {
        case .manual: return AppLocalization.string("Manual")
        case .smart: return AppLocalization.string("Smart")
        case .off: return AppLocalization.string("Off")
        }
    }

    /// The model chip's mark: a raised hand asks, sparkles judge, a struck
    /// shield runs without asking (Eric, 2026-12-03).
    var symbol: String {
        switch self {
        case .manual: return "hand.raised"
        case .smart: return "sparkles"
        case .off: return "shield.slash"
        }
    }
}

// MARK: - Capabilities

struct CapabilitySkill: Identifiable, Equatable {
    /// By name, as Hermes keys them: a list read again (or the kept one
    /// Hermes' answer replaces) draws only the rows that changed.
    var id: String { name }
    let name: String
    var description: String?
    var category: String?
    var enabled: Bool
    var provenance: String?
    var usage: Int?
    /// Hermes' skill lock (`hermes curator lock`): the agent can't change
    /// the skill, which stays usable. Nil from a Hermes without locks.
    var locked: Bool? = nil
}

struct CapabilityToolset: Identifiable, Equatable {
    var id: String { name }
    let name: String
    var description: String?
    var enabled: Bool
    var configured: Bool?
    var label: String?
    var tools: [String]?
}

// MARK: - Slash Commands

struct SlashCommand: Identifiable, Equatable {
    /// Stable identity: the protocol name. Descriptions are re-resolved per
    /// App Language, so a UUID minted at construction would make every
    /// language change look like a full list replacement to ForEach.
    var id: String { name }
    let name: String
    var aliases: [String] = []
    var description: String
    var category: String?
    var argsHint: String?
}

struct CapabilityMcpServer: Identifiable, Equatable {
    let id = UUID()
    let name: String
    var enabled: Bool
    var command: String?
    var url: String?
    var transport: String?
    var args: [String]?
    var tools: [String]?
}
