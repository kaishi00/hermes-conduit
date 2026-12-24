import Foundation

/// Slash commands typed in a kept chat's composer (the beside pane, the
/// Work panel's workstream, a chat window): run on that chat, never the
/// one on screen (Eric 2026-12-05, the pane's full composer, stage 3c). As
/// on the desktop pane: Hermes' own commands run in the chat's session and
/// print under its rows; /steer and /queue send by that mode; /stop stops
/// its turn; a new chat, a branch and the Model, Agents and context panels
/// are the chat's own column's, so the box says to open the chat for them.
extension AppState {
    /// Commands that act on the chat on screen through this phone's own
    /// panels or flows; the pane names the chat's own column for them.
    static let keptChatSlashNamesForTheChatsColumn: Set<String> = [
        "new", "reset", "clear", "branch", "fork", "agents", "tasks",
        "undo", "retry", "rollback", "compress", "compact",
        "background", "bg", "btw",
        "reload-mcp", "reload_mcp", "reload-skills", "reload_skills", "restart",
    ]

    /// The commands a kept chat's composer suggests: its own profile's on
    /// its own dashboard (a Bot Chat's bot's), as last read there, else the
    /// built-in ones; never the open chat's when that is another profile's
    /// (issue 4808).
    func keptChatSlashCommands(_ chat: BackgroundChat) -> [SlashCommand] {
        guard let runtime = keptChatRuntime(for: chat) else { return [] }
        return Self.slashCommands(for: keptChatRunsIn(chat), shownOwner: runtime.slashCatalogOwner,
                                  shown: runtime.slashCommands, byOwner: runtime.slashCommandsByOwner)
    }

    /// The profile a kept chat's turns run in, whatever profile was in use
    /// as it was left: a Bot Chat's bot's, or the one its session was opened
    /// for (a voice job's); else the chat's.
    func keptChatRunsIn(_ chat: BackgroundChat) -> String {
        // A kept Bot Chat's own bot, as it was left (its ids can carry an
        // alias of a chat it replaced, issue 4819); else the bot the catalog
        // read names for this chat when it is open (`slashCatalogScope`),
        // read on the chat's own dashboard. What was known as it was left
        // goes first: its ids can be another chat's by now, and its client
        // forgets a profile that is its own.
        chat.botChatCopyOwner?.bot ?? chat.runsIn ?? readingKeptChatRuntime(chat) { () -> String? in
            let ids = chat.sessionIDs.sorted()
            return ids.lazy.compactMap { self.botChatStoreProfile(forSessionID: $0) }.first
                ?? ids.lazy.compactMap { self.client?.sessionProfile(for: $0) }.first
        } ?? chat.profile
    }

    /// Requests about `target`, a kept chat's id, name the profile the chat
    /// runs in, whatever `client` had for it: one that took its dashboard's
    /// socket meanwhile may not know that id, or have another profile for it.
    func noteKeptChatProfile(_ chat: BackgroundChat, for target: String, on client: HermesClient) {
        client.noteSessionProfile(keptChatRunsIn(chat), for: [target])
    }

    /// `owner`'s commands on a runtime that shows `shownOwner`'s: those on
    /// screen when they are its, else its last read, else the built-in ones.
    static func slashCommands(
        for owner: String,
        shownOwner: String?,
        shown: [SlashCommand],
        byOwner: [String: [SlashCommand]]
    ) -> [SlashCommand] {
        if shownOwner == owner { return shown }
        return byOwner[owner] ?? builtInSlashCommands
    }

    /// Runs `text`, a slash command, in `chat`. False when it didn't go
    /// (the box keeps it): the chat can't take messages, or a /steer or
    /// /queue send failed.
    func runKeptChatSlashCommand(_ chat: BackgroundChat, text: String) async -> Bool {
        guard let command = Self.parseSlashCommand(text), canSendInKeptChat(chat) else { return false }
        let name = command.name
        switch name {
        case "steer", "s", "queue", "q":
            switch Self.steerOrQueueMessage(name: name, argument: command.argument) {
            case .note(let note):
                appendKeptChatNote(chat, note)
                return true
            case .queue(let plan):
                let note = await runQueueSlash(
                    plan,
                    store: chat.state.authorityQueue,
                    cancel: { await self.cancelKeptChatQueuedPrompt(chat, $0) },
                    cancelAll: { await self.cancelKeptChatQueuedPrompts(chat, $0) },
                    edit: { await self.editKeptChatQueuedPrompt(chat, $0, text: $1) }
                )
                appendKeptChatNote(chat, note)
                return true
            case .message(let words):
                // Goes as typed: `/steer /compact` steers with that text.
                let mode: BusyInputMode = (name == "steer" || name == "s") ? .steer : .queue
                return await sendInKeptChat(chat, text: words, busyMode: mode, returnsWordsIfItsPaneWent: false)
            }
        case "stop":
            await stopKeptChatReplyAndBackgroundProcesses(chat)
            return true
        case "help":
            appendKeptChatNote(chat, Self.formatSlashHelp())
            return true
        case "model" where command.argument.isEmpty, "yolo" where command.argument.isEmpty,
             // `/reload mcp` and `/reload skills`; bare `/reload` is Hermes'.
             "reload" where Self.reloadSubcommand(command.argument) != nil:
            // Names what was typed: bare `/reload` is another command.
            let typed = Self.reloadSubcommand(command.argument).map { "reload \($0.verb)" } ?? name
            chat.state.composerNotice = AppLocalization.string("Open the chat to run /\(typed).", table: .chat)
            return true
        default:
            if Self.keptChatSlashNamesForTheChatsColumn.contains(name),
               name != "restart" || !Self.isUsersOwnCommand(name, in: keptChatSlashCommands(chat)) {
                chat.state.composerNotice = AppLocalization.string("Open the chat to run /\(name).", table: .chat)
                return true
            }
        }
        guard let targetRuntime = keptChatRuntime(for: chat) else { return false }
        return await actAcrossAwaits(onRuntime: targetRuntime) {
            guard let client, let target = keptChatSendTarget(chat) else { return false }
            noteKeptChatProfile(chat, for: target, on: client)
            do {
                let result = try await executeGatewaySlash(client: client, sessionID: target, command: command.cleaned)
                try await applyKeptChatSlashResult(result, chat: chat, aliasArgument: command.argument, client: client, depth: 0)
            } catch {
                // Cancelled before Hermes answered: the box keeps the words.
                if error is CancellationError { return false }
                appendKeptChatNote(chat, Self.slashFailureNote(command: name, error: error))
            }
            return true
        }
    }

    /// What a command Hermes ran answered, for `chat`: printed under its
    /// rows, a prompt sent to it, words put in its own box, or an alias run
    /// again, as the chat on screen takes them (`handleSlashResult`).
    /// Throws only a cancellation, so the box keeps the command.
    private func applyKeptChatSlashResult(
        _ result: AnyCodable,
        chat: BackgroundChat,
        aliasArgument: String,
        client: HermesClient,
        depth: Int
    ) async throws {
        guard isKeptChat(chat) else {
            if let printed = Self.printedSlashOutput(result) { appendKeptChatNote(chat, printed) }
            return
        }
        guard depth < 4 else {
            appendKeptChatNote(chat, AppLocalization.string("⚠️ Too many command aliases."))
            return
        }
        let obj = result.objectValue ?? [:]
        let type = obj["type"]?.stringValue ?? ""
        let output = obj["output"]?.stringValue ?? obj["message"]?.stringValue ?? obj["notice"]?.stringValue ?? ""
        switch type {
        case "send", "skill":
            let message = obj["message"]?.stringValue ?? output
            // No composer puts these words back, so a pane gone meanwhile
            // returns them to the chat's draft.
            if !message.isEmpty, !(await sendInKeptChat(chat, text: message, returnsWordsIfItsPaneWent: true)), isKeptChat(chat) {
                // The command answered but its message didn't go: put it in
                // the chat's box rather than lose it.
                prefillKeptChatComposer(chat, message)
                chat.state.composerNotice = AppLocalization.string(
                    "Couldn't send here. Try again, or open the chat to send from there.", table: .chat
                )
            }
        case "prefill":
            if let notice = obj["notice"]?.stringValue, !notice.isEmpty { appendKeptChatNote(chat, notice) }
            let message = obj["message"]?.stringValue ?? output
            if !message.isEmpty { prefillKeptChatComposer(chat, message) }
        case "alias":
            let aliasTarget = obj["target"]?.stringValue ?? obj["command"]?.stringValue ?? obj["name"]?.stringValue ?? ""
            guard !aliasTarget.isEmpty else {
                if !output.isEmpty { appendKeptChatNote(chat, output) }
                return
            }
            let nestedCommand = aliasArgument.isEmpty ? aliasTarget : "\(aliasTarget) \(aliasArgument)"
            // Read again after the await: a rebound id is never a target.
            // None left: the box keeps the command, as for a cancellation.
            guard let target = keptChatSendTarget(chat) else { throw CancellationError() }
            noteKeptChatProfile(chat, for: target, on: client)
            do {
                let nested = try await executeGatewaySlash(client: client, sessionID: target, command: nestedCommand)
                // Each hop keeps the typed argument, as on screen.
                try await applyKeptChatSlashResult(nested, chat: chat, aliasArgument: aliasArgument, client: client, depth: depth + 1)
            } catch {
                if error is CancellationError { throw error }
                appendKeptChatNote(chat, Self.slashFailureNote(command: aliasTarget, error: error))
            }
        default:
            if !output.isEmpty { appendKeptChatNote(chat, output) }
        }
    }

    /// A note under `chat`'s rows, kept for it as the chat on screen's
    /// command output is (issue 3394), so the chat shows it when opened.
    func appendKeptChatNote(_ chat: BackgroundChat, _ text: String) {
        let id = "slash-\(UUID().uuidString)"
        let timestamp = Self.reviewTimestampFormatter.string(from: Date())
        act(on: chat) {
            // Above the live thinking card's eventual row, as on screen.
            settleReasoningSegmentIntoTranscript()
            messages.append(ChatMessage(id: id, role: .system, content: text, rawContent: nil, timestamp: timestamp, author: nil))
        }
        besideChatLive.moved(chat)
        if let target = keptChatSendTarget(chat) {
            readingKeptChatRuntime(chat) {
                persistLeftChatNote(text, id: id, timestamp: timestamp, profile: chat.profile, runtimeSessionID: target)
            }
        }
    }

    /// Words a command gave back for `chat`'s own box.
    /// /stop in a kept chat, as Hermes' own /stop and the chat on screen's
    /// (`stopReplyAndBackgroundProcesses`): the reply, then the chat's
    /// background processes, with a line under its rows saying what stopped.
    private func stopKeptChatReplyAndBackgroundProcesses(_ chat: BackgroundChat) async {
        var lines: [String] = []
        var replyMayStillRun = false
        if chat.isRunning {
            if await stopKeptChatTurn(chat) || !chat.isRunning {
                lines.append(AppLocalization.string("Stopped the reply."))
                chat.state.composerNotice = nil
            } else {
                replyMayStillRun = true
                chat.state.showFailedStopNotice()
            }
        }
        guard let targetRuntime = keptChatRuntime(for: chat) else { return }
        let more: [String] = await actAcrossAwaits(onRuntime: targetRuntime) {
            guard let client, let target = keptChatSendTarget(chat) else { return [] }
            noteKeptChatProfile(chat, for: target, on: client)
            do {
                let stoppedCount: Int
                if let stopProcesses = chatResumeLifecycleOperations.stopProcesses {
                    stoppedCount = try await stopProcesses(client, target)
                } else {
                    stoppedCount = try await client.stopProcesses(sessionId: target)
                }
                if stoppedCount > 0 { return [AppLocalization.string("Background processes stopped: \(stoppedCount)")] }
            } catch where HermesClient.isMissingRPCMethod(error) {
            } catch {
                return [AppLocalization.string("⚠️ Command failed: \(UserFacingError.message(for: error))")]
            }
            return []
        }
        lines += more
        if lines.isEmpty, !replyMayStillRun { lines.append(AppLocalization.string("Nothing was running.")) }
        guard !lines.isEmpty else { return }
        appendKeptChatNote(chat, lines.joined(separator: "\n"))
    }

    func prefillKeptChatComposer(_ chat: BackgroundChat, _ text: String) {
        chat.state.composerPrefillDraftKey = KeptComposerChat(chat, appState: self).composerDraftKeyOnScreen
        chat.state.composerPrefillText = text
        chat.state.composerPrefillToken = UUID()
    }
}
