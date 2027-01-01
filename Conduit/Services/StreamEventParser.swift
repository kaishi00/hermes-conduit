import Foundation

/// Pure-function stream event parser extracted from HermesClient so the
/// gateway-to-app boundary can be unit-tested without a live WebSocket.
enum StreamEventParser {
    /// A `message.complete` whose turn ended on an error (`status:
    /// "error"`): the error card's facts. Nil for any other event.
    static func turnFailure(params: AnyCodable) -> TurnFailure? {
        guard let obj = params.objectValue, obj["type"]?.stringValue == "message.complete" else { return nil }
        return TurnFailure.parse(obj["payload"]?.objectValue)
    }

    /// Hermes' notice that a message waiting in a chat's queue won't run
    /// (`SessionAuthority._settle_cancelled`): one the user took back or
    /// edited, one put into the running reply, or a background update a
    /// newer one replaced. It comes as a `message.complete` with no text and
    /// no `status`, while another turn may be running in the chat, so it is
    /// no turn's end: a turn's own always says its `status`. The queue's
    /// rows come with `session.info`.
    static func isWithdrawnFromQueue(_ event: [String: AnyCodable]?) -> Bool {
        guard event?["type"]?.stringValue == "message.complete",
              let payload = event?["payload"]?.objectValue,
              let outcome = payload["outcome"]?.stringValue else { return false }
        return (outcome == "cancelled" || outcome == "steered")
            && payload["status"]?.stringValue == nil
            && ["text", "content", "rendered"].allSatisfy { (payload[$0]?.stringValue ?? "").isEmpty }
    }

    /// That notice for whoever waits on the message's own answer (a call's
    /// request): none is coming. One put into the running reply is answered
    /// there, by the turn's own end.
    private static func withdrawn(_ event: [String: AnyCodable]) -> StreamEvent? {
        let payload = event["payload"]?.objectValue
        guard payload?["outcome"]?.stringValue == "cancelled",
              let sessionId = event["session_id"]?.stringValue, !sessionId.isEmpty,
              let admissionID = payload?["admission_id"]?.stringValue, !admissionID.isEmpty else { return nil }
        return .queuedMessageWithdrawn(sessionId: sessionId, admissionID: admissionID)
    }

    static func parse(params: AnyCodable) -> StreamEvent? {
        guard let obj = params.objectValue else { return nil }
        if isWithdrawnFromQueue(obj) { return withdrawn(obj) }
        let type = obj["type"]?.stringValue ?? ""
        let sessionId = obj["session_id"]?.stringValue ?? ""
        let payload = obj["payload"]?.objectValue

        // Per-type required-field guards below are intentional: some events
        // carry ids/fields their consumers require and are rejected here,
        // while others degrade to optional fields. Do not widen or narrow a
        // single guard without checking its consumers.
        switch type {
        case "message.start":
            return .messageStart(sessionId: sessionId)

        case "message.delta":
            let text = payload?["text"]?.stringValue ?? obj["text"]?.stringValue ?? ""
            if text.isEmpty { return nil }
            return .messageDelta(sessionId: sessionId, text: text)

        case "reasoning.delta", "message.reasoning", "message.reasoning.delta":
            let text: String
            if let reasoning = payload?["reasoning"]?.stringValue {
                text = reasoning
            } else if let reasoningContent = payload?["reasoning_content"]?.stringValue {
                text = reasoningContent
            } else if let payloadText = payload?["text"]?.stringValue {
                text = payloadText
            } else if let content = payload?["content"]?.stringValue {
                text = content
            } else if let reasoning = obj["reasoning"]?.stringValue {
                text = reasoning
            } else {
                text = obj["text"]?.stringValue ?? ""
            }
            if text.isEmpty { return nil }
            return .reasoningDelta(sessionId: sessionId, text: text)

        case "message.complete":
            let messageId = payload?["message_id"]?.stringValue
                ?? payload?["id"]?.stringValue
                ?? payload?["message"]?.objectValue?["id"]?.stringValue
                ?? obj["message_id"]?.stringValue
                ?? obj["id"]?.stringValue
            let content = payload?["content"]?.stringValue
                ?? payload?["text"]?.stringValue
                ?? payload?["rendered"]?.stringValue
            let reasoning = payload?["reasoning"]?.stringValue
            let alreadyShown = payload?["response_previewed"]?.boolValue == true
                || payload?["response_reused"]?.boolValue == true
            return .messageComplete(
                sessionId: sessionId,
                messageId: messageId,
                content: content,
                reasoning: reasoning,
                alreadyShown: alreadyShown
            )

        case "message.interim":
            let text = payload?["text"]?.stringValue ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .messageInterim(
                sessionId: sessionId,
                text: text,
                alreadyStreamed: payload?["already_streamed"]?.boolValue == true
            )

        case "message.reaction":
            guard let rowId = HermesClient.exactIntValue(payload?["row_id"]), rowId > 0 else { return nil }
            return .messageReaction(
                sessionId: sessionId,
                rowId: rowId,
                reactions: MessageNormalizer.messageReactions(from: payload?["reactions"]),
                role: payload?["role"]?.stringValue ?? ""
            )

        case "user.message":
            // A user message another client of this session sent (only
            // some gateways announce it; the row is already stored). Text
            // only says it is someone else's: the transcript reads it.
            // Words added to a running turn come without Hermes' wrapper,
            // as the stored row reads.
            let sent = payload?["text"]?.stringValue ?? ""
            let text = payload?["display_kind"]?.stringValue == "steer" ? MessageNormalizer.steerText(fromMarker: sent) : sent
            guard !sessionId.isEmpty,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .userMessage(
                sessionId: sessionId,
                rowId: HermesClient.exactIntValue(payload?["row_id"]),
                text: text,
                origin: payload?["origin"]?.stringValue
            )

        case "sessions.changed":
            // Hermes' change watcher: a stored session row moved (a new
            // message, a rename, a deletion), whichever process wrote it.
            // Session-less, sent to every client of the gateway.
            return .sessionsChanged

        case "error":
            return .messageError(sessionId: sessionId, message: payload?["message"]?.stringValue ?? AppLocalization.string("Hermes reported an error.", table: .chat))

        case "message.interrupted", "session.interrupted":
            return .messageInterrupted(sessionId: sessionId)

        case "session.busy":
            let busy = payload?["busy"]?.boolValue ?? false
            return .sessionBusy(sessionId: sessionId, busy: busy)

        case "session.info":
            return .sessionInfo(sessionId: sessionId, snapshot: SessionRuntimeSnapshot(object: payload ?? [:]))

        case "status.update":
            // A status edge without a session id cannot drive any
            // conversation-scoped state; reject it rather than letting an
            // empty key into compaction bookkeeping.
            guard !sessionId.isEmpty else { return nil }
            let kindRaw = payload?["kind"]?.stringValue ?? ""
            let kind: StatusUpdateKind
            switch kindRaw {
            case "compacting": kind = .compacting
            case "compacted": kind = .compacted
            default: kind = .other(kindRaw)
            }
            return .statusUpdate(sessionId: sessionId, kind: kind, text: payload?["text"]?.stringValue)

        case "session.title":
            let storedSessionId = payload?["session_id"]?.stringValue ?? ""
            let title = payload?["title"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !storedSessionId.isEmpty, !title.isEmpty else { return nil }
            return .sessionTitle(
                runtimeSessionId: sessionId,
                storedSessionId: storedSessionId,
                title: title
            )

        case "tool.start", "tool_call":
            let toolID = ["tool_id", "tool_call_id", "call_id"]
                .compactMap { payload?[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            // A wrapper resolved here shows the tool's own arguments, as saved
            // history does, not the envelope (whose `name` read as the subject).
            if let call = Self.wrappedCall(payload) {
                return .toolStart(
                    sessionId: sessionId, toolName: call.name, toolInput: call.arguments, toolID: toolID,
                    limit: ToolStepLimit.of(
                        toolName: call.name, arguments: call.arguments, deadline: payload?["deadline_s"]?.doubleValue
                    )
                )
            }
            let name = payload?["name"]?.stringValue ?? ""
            let input = payload?["args_text"]?.descriptiveStringValue
                ?? payload?["context"]?.descriptiveStringValue
                ?? payload?["input"]?.descriptiveStringValue
                ?? payload?["arguments"]?.descriptiveStringValue
                ?? payload?["args"]?.descriptiveStringValue
            // The first of them that holds arguments: a host can send a null one.
            let arguments = ["args", "arguments", "input"].lazy
                .compactMap { payload?[$0]?.anyValue }
                .first { $0 is [String: Any] || $0 is String }
            let limit = ToolStepLimit.of(
                toolName: name, arguments: arguments, deadline: payload?["deadline_s"]?.doubleValue
            )
            return .toolStart(sessionId: sessionId, toolName: name, toolInput: input, toolID: toolID, limit: limit)

        case "tool.progress":
            guard let toolID = payload?["tool_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !toolID.isEmpty,
                  let progress = ToolStepProgress(
                      progress: payload?["progress"]?.doubleValue,
                      total: payload?["total"]?.doubleValue,
                      percent: payload?["percent"]?.doubleValue,
                      message: payload?["message"]?.stringValue
                  ) else { return nil }
            return .toolProgress(sessionId: sessionId, toolID: toolID, progress: progress)

        case "tool.complete", "tool_result":
            let name = Self.liveToolName(payload)
            let toolID = ["tool_id", "tool_call_id", "call_id"]
                .compactMap { payload?[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            let output = payload?["output"]?.descriptiveStringValue ?? payload?["result"]?.descriptiveStringValue
            return .toolComplete(sessionId: sessionId, toolName: name, toolOutput: output, toolID: toolID)

        case "review.summary":
            guard let payload, let review = MessageNormalizer.reviewActivity(
                from: payload,
                eventSessionId: sessionId,
                allowUnprefixedSummary: true
            ) else { return nil }
            return .reviewSummary(sessionId: sessionId, activity: review)

        case "approval.settled", "clarify.settled":
            guard !sessionId.isEmpty, let id = payload?["prompt_id"]?.stringValue, !id.isEmpty else { return nil }
            let reason = payload?["reason"]?.stringValue
            return .jobPromptClosed(sessionId: sessionId, requestID: id, approval: type == "approval.settled",
                                    continues: reason == nil || reason == "resolved" ? nil : false)

        case "clarify", "clarify.request":
            guard let payload,
                  let clarify = MessageNormalizer.clarifyActivity(from: payload) else { return nil }
            return .clarify(sessionId: sessionId, activity: clarify)

        case "clarify.expire":
            let requestId = (payload?["request_id"]?.stringValue
                ?? payload?["requestId"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !requestId.isEmpty else { return nil }
            return .clarifyExpire(sessionId: sessionId, requestId: requestId, reason: nil)

        case "request.cancel":
            // The gateway withdrew a server→client request (timeout,
            // interrupt, shutdown). A clarify card is keyed by the server
            // request id, so it expires exactly like `clarify.expire`. An
            // approval card is keyed by its queue id, so HermesClient (which
            // holds the srq → queue id mapping) emits `.approvalWithdrawn`.
            // For a clarify, `resolved` means it was answered, never an
            // expiry: by this device (its card already shows it) or
            // elsewhere, on the phone's notification or a call (the plugin
            // withdraws Hermes' card then, issue 3105), and
            // `superseded` that the user wrote a message instead. Masked
            // input prompts expire the same way, and keep `resolved` so a
            // card another surface answered says so.
            let method = payload?["method"]?.stringValue ?? ""
            let requestId = (payload?["id"]?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !requestId.isEmpty else { return nil }
            // A missing reason is not a timeout: only the legacy
            // clarify.expire (reason nil) or an explicit "timeout" says so.
            let reason = payload?["reason"]?.stringValue ?? ""
            if method == "clarify" {
                return .clarifyExpire(sessionId: sessionId, requestId: requestId, reason: reason)
            }
            if InputPromptActivity.Kind(rawValue: method) != nil {
                return .inputPromptExpire(sessionId: sessionId, requestId: requestId, reason: reason)
            }
            return nil

        case "connection.request", "connection.update":
            // The connect card Hermes waits on: every frame carries the
            // operation's whole snapshot, the settlement included.
            guard let payload,
                  let activity = ConnectionActivity.from(payload: payload, sessionId: sessionId) else { return nil }
            return .connection(sessionId: activity.sessionId, activity: activity)

        case "approval.request":
            guard let payload,
                  let approval = MessageNormalizer.approvalActivity(from: payload, sessionId: sessionId) else { return nil }
            return .approval(sessionId: sessionId, activity: approval)

        case "context.update", "session.context":
            let percent = payload?["context_percent"]?.doubleValue ?? 0
            let used = payload?["context_used"]?.intValue ?? 0
            let max = payload?["context_max"]?.intValue ?? 0
            return .contextUpdate(sessionId: sessionId, percent: percent, used: used, max: max)

        case "session.usage":
            // Hermes' live usage tick, about once a second while a turn
            // runs: the context fields sit under `usage`, and are all
            // absent while the window is unknown. An unknown window is
            // no reading, not an empty one. It also carries the prompt
            // cache's deadline, which an idle keep-alive moves on, and a
            // model switch, compaction or /new sends alone, as 0.
            let promptCache = PromptCacheReading(frame: payload)
            var context: ContextReading?
            if let usage = payload?["usage"]?.objectValue,
               let max = usage["context_max"]?.intValue, max > 0 {
                let used = usage["context_used"]?.intValue ?? 0
                let percent = usage["context_percent"]?.doubleValue ?? (Double(used) / Double(max) * 100)
                context = ContextReading(percent: percent, used: used, max: max)
            }
            guard context != nil || promptCache != .unchanged else { return nil }
            return .usageTick(sessionId: sessionId, context: context, promptCache: promptCache)

        case "session.control.update":
            guard !sessionId.isEmpty, let snapshot = SessionControlSnapshot(obj["payload"]) else { return nil }
            return .sessionControl(sessionId: sessionId, snapshot: snapshot)

        case "notification.show":
            guard let notice = HermesNotice(payload: payload) else { return nil }
            return .notice(sessionId: sessionId, notice: notice)

        case "notification.clear":
            let key = payload?["key"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !key.isEmpty else { return nil }
            return .noticeClear(sessionId: sessionId, key: key, everyChat: payload?["scope"]?.stringValue == "account")

        case "cwd.update", "workspace.update":
            let cwd = payload?["cwd"]?.stringValue ?? ""
            return .cwdUpdate(sessionId: sessionId, cwd: cwd)

        case "model.update":
            let model = payload?["model"]?.stringValue ?? ""
            let provider = payload?["provider"]?.stringValue ?? ""
            return .modelUpdate(sessionId: sessionId, model: model, provider: provider)

        case "background.complete", "btw.complete":
            let text = (payload?["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let question = payload?["question"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .sideAgentComplete(
                sessionId: sessionId,
                kind: type == "btw.complete" ? .btw : .background,
                taskId: payload?["task_id"]?.stringValue ?? "",
                text: text,
                question: question?.isEmpty == false ? question : nil
            )

        case let eventType where eventType.hasPrefix("subagent."):
            guard let payload else { return nil }
            let activity = Self.delegateAgentActivity(from: payload, eventType: eventType, sessionId: sessionId)
            return .delegateAgent(sessionId: sessionId, activity: activity)

        default:
            return .unparsed(payload: obj.mapValues { $0.anyValue })
        }
    }

    /// The tool a live event names. Hermes names the deferred tool a
    /// Tool Search `tool_call` ran; a wrapper name is resolved from its
    /// envelope in case a gateway sends it unresolved.
    private static func liveToolName(_ payload: [String: AnyCodable]?) -> String {
        wrappedCall(payload)?.name ?? payload?["name"]?.stringValue ?? ""
    }

    /// The tool a wrapper-named live event ran, from its envelope.
    private static func wrappedCall(_ payload: [String: AnyCodable]?) -> ToolSearchBridge.Call? {
        guard ToolSearchBridge.isWrapper(payload?["name"]?.stringValue) else { return nil }
        return ToolSearchBridge.underlyingCall((payload?["args"] ?? payload?["arguments"])?.anyValue)
    }

    private static func delegateAgentActivity(from payload: [String: AnyCodable], eventType: String, sessionId: String) -> DelegateAgentActivity {
        // Hermes names the agent `subagent_id`; every subagent.* event for one
        // agent carries it. Without it each progress event became its own
        // "Running" card (#492). Older emitters omit it: their goal and slot
        // in the batch still name one agent, within this session.
        func nonEmpty(_ key: String) -> String? {
            payload[key]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        }
        let subagentID = nonEmpty("subagent_id")
        let goal = payload["goal"]?.stringValue ?? payload["task"]?.stringValue ?? ""
        let taskIndex = payload["task_index"]?.intValue ?? 0
        let delegationID = nonEmpty("delegation_id")
        // A delegation id and slot name the agent alone, so a frame that
        // omits the goal still lands on its card.
        let id = subagentID ?? nonEmpty("id") ?? nonEmpty("agent_id")
            ?? (delegationID.map { "\(sessionId)/\($0)#\(taskIndex)" } ?? "\(sessionId)/#\(taskIndex):\(goal)")
        let statusValue = payload["status"]?.stringValue ?? {
            if eventType.contains("fail") { return "failed" }
            if eventType.contains("interrupt") { return "interrupted" }
            if eventType.contains("complete") || eventType.contains("finish") { return "completed" }
            if eventType.contains("spawn") { return "queued" }
            return "running"
        }()
        let status: DelegateAgentActivity.Status
        switch statusValue.lowercased() {
        // Hermes' other terminal states.
        case "error", "timeout": status = .failed
        // An end event's status always means the agent ended.
        case let value: status = DelegateAgentActivity.Status(rawValue: value)
            ?? (eventType.contains("fail") ? .failed
                : eventType.contains("interrupt") ? .interrupted
                : eventType.contains("complete") || eventType.contains("finish") ? .completed
                : .running)
        }
        let text = payload["text"]?.stringValue ?? payload["message"]?.stringValue ?? payload["summary"]?.stringValue ?? ""
        let kind: DelegateAgentActivity.StreamLine.Kind = eventType.contains("tool") ? .tool : eventType.contains("thinking") ? .thinking : eventType.contains("progress") ? .progress : .summary
        let lines = text.isEmpty ? [] : [DelegateAgentActivity.StreamLine(kind: kind, text: text, isError: status == .failed)]
        var activity = DelegateAgentActivity(
            id: id,
            // Empty when the event names no goal: the card says "Delegate agent".
            goal: goal,
            model: nonEmpty("model"),
            status: status,
            taskCount: payload["task_count"]?.intValue ?? 1,
            taskIndex: taskIndex,
            currentTool: nonEmpty("tool_name") ?? nonEmpty("tool") ?? nonEmpty("current_tool"),
            summary: nonEmpty("summary"),
            stream: lines,
            hasGatewayID: subagentID != nil
        )
        // A running agent's first event is about when it started (the
        // card keeps the first one, `merged`); an end says how long it ran
        // when Hermes counts it (`duration_seconds`, issue 1553).
        if status == .running { activity.startedAt = activity.updatedAt }
        if !status.isActive, let seconds = payload["duration_seconds"]?.doubleValue, seconds.isFinite, seconds >= 0 {
            activity.duration = seconds
        }
        return activity
    }
}
