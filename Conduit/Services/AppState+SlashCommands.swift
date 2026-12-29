//
//  AppState+SlashCommands.swift
//  Conduit
//
//  Slash commands: the catalog, running a command on the phone or the
//  gateway, edit and resend, rewinding turns, and reloading MCP servers
//  and skills. Moved out of AppState.swift (issue 828).
//

import SwiftUI
import Combine
import CryptoKit
import OSLog
import UIKit
import WebKit

extension AppState {
    // MARK: - /new and Hermes' plugins

    /// The plugin's route for it, and the capability that lists it.
    static let sessionReplacedPath = "/api/plugins/conduit_push/sessions/replaced"
    static let sessionReplacedCapability = "new-chat-reset"

    /// `/new` left `old` for `created`: the notifier plugin runs Hermes'
    /// `on_session_reset` hook for the two, which other plugins act on (one
    /// carries a hand-off note into the new chat, issue 5498). The chat left
    /// stays open. Best effort: the new chat is there either way, and a
    /// plugin known not to have the route is asked nothing.
    func tellHermesChatWasReplaced(_ old: String, by created: String) {
        guard old != created else { return }
        if let sessionReplaced = chatResumeLifecycleOperations.sessionReplaced {
            sessionReplaced(old, created)
            return
        }
        switch notifierPlugin.state {
        case .predatesCapabilities: return
        case .reported(_, let capabilities) where !capabilities.contains(Self.sessionReplacedCapability): return
        case .reported, .unknown: break // Not heard from yet, as right after connecting: ask anyway.
        }
        guard let bridge = dashboardTicketBridge else { return }
        let path = DashboardPath.withProfile(
            Self.sessionReplacedPath, profile: activeProfile,
            parameter: notifierPlugin.dashboardProfileParameter)
        Task {
            do {
                _ = try await bridge.requestJSON(
                    path: path, method: "POST", body: ["old_session_id": old, "new_session_id": created])
            } catch {
                sessionCatalogLog.debug("Hermes' plugins weren't told of /new: \(LogRedaction.describing(error), privacy: .public)")
            }
        }
    }

    // MARK: - Slash Commands

    /// Keep the common Hermes commands discoverable even when an older gateway
    /// returns only skill entries from `commands.catalog`. Commands Conduit
    /// does not own locally still run through slash.exec / command.dispatch.
    /// Internal so localization tests can pin the protocol-value invariants
    /// (raw name/aliases, localized display copy) across every App Language.
    static var builtInSlashCommands: [SlashCommand] { [
        SlashCommand(name: "new", aliases: ["reset", "clear"], description: AppLocalization.string("Start a new conversation"), category: AppLocalization.string("Session")),
        SlashCommand(name: "branch", aliases: ["fork"], description: AppLocalization.string("Branch this conversation into a new chat"), category: AppLocalization.string("Session")),
        SlashCommand(name: "model", description: AppLocalization.string("Open the model and run settings"), category: AppLocalization.string("Session")),
        SlashCommand(name: "yolo", description: AppLocalization.string("Toggle automatic tool approval"), category: AppLocalization.string("Session")),
        SlashCommand(name: "help", aliases: ["commands"], description: AppLocalization.string("Show available slash commands"), category: AppLocalization.string("Session")),
        SlashCommand(name: "agents", aliases: ["tasks"], description: AppLocalization.string("Show this chat's agents and background processes"), category: "Hermes"),
        SlashCommand(name: "approvals", description: AppLocalization.string("Show or set approval mode"), category: "Hermes"),
        SlashCommand(name: "background", aliases: ["bg"], description: AppLocalization.string("Run a prompt in the background"), category: "Hermes"),
        SlashCommand(name: "btw", description: AppLocalization.string("Ask a side question about this chat"), category: "Hermes"),
        SlashCommand(name: "compress", aliases: ["compact"], description: AppLocalization.string("Compress this conversation context"), category: "Hermes"),
        SlashCommand(name: "debug", description: AppLocalization.string("Create a debug report"), category: "Hermes"),
        SlashCommand(name: "goal", description: AppLocalization.string("Manage this session's standing goal"), category: "Hermes"),
        SlashCommand(name: "personality", description: AppLocalization.string("Switch the session personality"), category: "Hermes"),
        SlashCommand(name: "reload-mcp", aliases: ["reload_mcp"], description: AppLocalization.string("Reload MCP servers from config"), category: "Hermes"),
        SlashCommand(name: "reload-skills", aliases: ["reload_skills"], description: AppLocalization.string("Rescan installed skills"), category: "Hermes"),
        SlashCommand(name: "queue", aliases: ["q"], description: AppLocalization.string("Queue a prompt for the next turn"), category: "Hermes"),
        SlashCommand(name: "restart", description: AppLocalization.string("Restart the gateway"), category: "Hermes"),
        SlashCommand(name: "retry", description: AppLocalization.string("Retry the last user message"), category: "Hermes"),
        SlashCommand(name: "rollback", description: AppLocalization.string("List or restore file checkpoints"), category: "Hermes"),
        SlashCommand(name: "status", description: AppLocalization.string("Show current session status"), category: "Hermes"),
        SlashCommand(name: "steer", aliases: ["s"], description: AppLocalization.string("Steer the current run"), category: "Hermes"),
        SlashCommand(name: "stop", description: AppLocalization.string("Stop the reply and background processes"), category: "Hermes"),
        SlashCommand(name: "undo", description: AppLocalization.string("Remove the last user and assistant exchange"), category: "Hermes"),
        SlashCommand(name: "usage", description: AppLocalization.string("Show this session's token usage"), category: "Hermes"),
        SlashCommand(name: "version", description: AppLocalization.string("Show the Hermes Agent version"), category: "Hermes")
    ]
    }

    /// Hermes commands its `slash.exec` refuses for a chat like Conduit's
    /// (`unsupported_command`) that Conduit has no route of its own for:
    /// the `refused` rows of Hermes' gateway command parity table
    /// (website/docs/developer-guide/gateway-command-parity.md), minus the
    /// ones `executeSlashCommand` handles. Names and aliases. They stay out
    /// of the suggestions; typed anyway, they go to Hermes, where
    /// `command.dispatch` runs a user quick command (or plugin command) of
    /// that name first, and its refusal says what to use when none does.
    /// Names Hermes main has retired (`/snapshot`
    /// for `/backup snapshot`, …) stay: they run nothing there, and the
    /// released Hermes still refuses them. The weekly parity check
    /// (scripts/check-hermes-slash-parity.py) flags when Hermes' table and
    /// this list drift apart. `reload` is here on purpose although
    /// `/reload mcp` and `/reload skills` run natively: only bare `/reload`
    /// (the terminal's .env) has no route, so it stays out of the
    /// suggestions (the parity check's `PARTIAL_ROUTES`).
    static let slashCommandsWithoutConduitRoute: Set<String> = [
        "backup", "battery", "browser", "config", "copy", "discard",
        "export", "focus", "handoff", "hatch", "generate-pet", "history",
        "image", "import", "indicator", "journey", "learning", "mcp", "memory-graph",
        "mute", "palette", "paste", "pet", "platform", "plugins", "prompt",
        "compose", "quit", "exit", "redraw", "reload", "resume", "rewind",
        "save", "sessions", "sethome", "set-home", "skin",
        "snapshot", "snap", "start", "statusbar", "sb", "subscription",
        "upgrade", "timestamps", "ts", "tools", "topic", "update",
        "wake", "worktree"
    ]

    /// Commands that set or change the chat's goal, loop or heartbeat
    /// (Hermes runs them); the dock above the composer reads them after.
    static let sessionControlCommands: Set<String> = ["goal", "subgoal", "loop", "proactive", "heartbeat", "hb"]

    /// The category `commands.catalog` lists the user's `quick_commands`
    /// under (Hermes' tui_gateway `command_discovery`).
    static let userSlashCommandsCategory = "User commands"

    /// Whether `name` is one of the user's own quick commands, which Hermes
    /// runs before any command of its own or Conduit's.
    static func isUsersOwnCommand(_ name: String, in catalog: [SlashCommand]) -> Bool {
        catalog.contains { $0.name == name && $0.category == userSlashCommandsCategory }
    }

    static func normalizedSlashCatalog(_ payload: AnyCodable) -> [SlashCommand] {
        let object = payload.objectValue ?? [:]
        var commands: [String: SlashCommand] = [:]

        // `isUsers`: one of the user's own quick commands, which Hermes runs
        // before its built-ins (`command.dispatch`), so a name the hidden
        // list holds (`/update`, `/save`, …) is still theirs to see.
        func add(_ command: SlashCommand, isUsers: Bool = false) {
            guard !command.name.isEmpty, commands[command.name] == nil,
                  isUsers || !slashCommandsWithoutConduitRoute.contains(command.name) else { return }
            commands[command.name] = command
        }

        if let categories = object["categories"]?.arrayValue {
            for category in categories {
                guard let categoryObject = category.objectValue else { continue }
                let categoryName = categoryObject["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let isUsers = categoryName == userSlashCommandsCategory
                for pair in categoryObject["pairs"]?.arrayValue ?? [] {
                    if let command = slashCommand(from: pair, category: categoryName) {
                        add(command, isUsers: isUsers)
                    }
                }
            }
        }

        for pair in object["pairs"]?.arrayValue ?? [] {
            if let command = slashCommand(from: pair, category: AppLocalization.string("Skills & extensions")) {
                add(command)
            }
        }

        if let canon = object["canon"]?.objectValue {
            for (rawAlias, rawCanonical) in canon {
                let alias = normalizedSlashName(rawAlias)
                let canonical = normalizedSlashName(rawCanonical.stringValue ?? "")
                guard !alias.isEmpty, alias != canonical, var command = commands[canonical] else { continue }
                if !command.aliases.contains(alias) {
                    command.aliases.append(alias)
                    command.aliases.sort()
                    commands[canonical] = command
                }
            }
        }

        for builtin in builtInSlashCommands {
            if commands[builtin.name] == nil {
                commands[builtin.name] = builtin
            }
        }

        return commands.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// `commands.catalog`'s `sub` ("/fast" → ["normal", "fast", …]) by bare
    /// command name. Where a command's `commands` entry narrows its words
    /// for a client (`desktop_subcommands`, e.g. `/skills` without the
    /// interactive hub), the narrower list wins.
    static func slashSubcommandMap(_ payload: AnyCodable) -> [String: [String]] {
        let object = payload.objectValue ?? [:]
        let meta = object["commands"]?.objectValue ?? [:]
        var map: [String: [String]] = [:]
        for (rawName, value) in object["sub"]?.objectValue ?? [:] {
            let name = normalizedSlashName(rawName)
            guard !name.isEmpty,
                  !slashCommandsWithoutConduitRoute.contains(name) else { continue }
            let narrowed = meta["/" + name]?.objectValue?["desktop_subcommands"]?.arrayValue
            let words = (narrowed ?? value.arrayValue ?? [])
                .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.contains(" ") }
            if !words.isEmpty { map[name] = words }
        }
        return map.merging(conduitSlashSubcommands) { hermes, _ in hermes }
    }

    /// Argument words for commands Conduit runs itself, which Hermes'
    /// catalog lists none for: `/reload-mcp now` reloads without asking.
    static let conduitSlashSubcommands: [String: [String]] = ["reload-mcp": ["now", "always"]]

    private static func slashCommand(from value: AnyCodable, category: String?) -> SlashCommand? {
        if let pair = value.arrayValue, let rawName = pair.first?.stringValue {
            let name = normalizedSlashName(rawName)
            guard !name.isEmpty else { return nil }
            let description = pair.dropFirst().first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return SlashCommand(name: name, description: description?.isEmpty == false ? description! : AppLocalization.string("Hermes command"), category: category)
        }
        guard let object = value.objectValue else { return nil }
        let name = normalizedSlashName(object["name"]?.stringValue ?? object["command"]?.stringValue ?? "")
        guard !name.isEmpty else { return nil }
        return SlashCommand(
            name: name,
            aliases: (object["aliases"]?.arrayValue ?? [])
                .compactMap { $0.stringValue }
                .map { normalizedSlashName($0) }
                .filter { !$0.isEmpty },
            description: object["description"]?.stringValue ?? object["desc"]?.stringValue ?? AppLocalization.string("Hermes command"),
            category: category,
            argsHint: object["args_hint"]?.stringValue ?? object["argsHint"]?.stringValue
        )
    }

    private static func normalizedSlashName(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^/+", with: "", options: .regularExpression)
            .lowercased()
    }

    static func parseSlashCommand(_ text: String) -> (name: String, argument: String, cleaned: String)? {
        let trimmed = text.replacingOccurrences(of: "^\\s+", with: "", options: .regularExpression)
        guard trimmed.hasPrefix("/") else { return nil }
        let cleaned = trimmed.replacingOccurrences(of: "^/+", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleaned.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = parts.first else { return nil }
        return (normalizedSlashName(String(first)), parts.count > 1 ? String(parts[1]) : "", cleaned)
    }

    /// The profile whose commands the open chat takes, and the one the
    /// catalog read names: a Bot Chat's bot's, which it runs in whatever
    /// profile is in use (nil for any other chat, which `scopeParams`
    /// scopes as before); and the key the catalog is kept under, which
    /// also counts the profile a chat was opened under (issue 4808).
    func slashCatalogScope(using client: HermesClient) -> (named: String?, owner: String) {
        guard let sessionID = activeSessionId, !sessionID.isEmpty else { return (nil, activeProfile) }
        let named = botChatStoreProfile(forSessionID: sessionID)
        return (named, named ?? client.sessionProfile(for: sessionID) ?? activeProfile)
    }

    /// Back to the built-in commands, which stand in until a profile's own
    /// catalog is read, every profile's kept catalog forgotten (another
    /// server, or another profile in use).
    func resetSlashCatalog() {
        showSlashCatalog(of: nil)
        slashCatalogAskedOwner = nil
        slashCatalogPayloads = [:]
        slashCommandsByOwner = [:]
    }

    /// Shows `owner`'s last catalog read on this runtime, or the built-in
    /// commands when there is none: never another profile's.
    func showSlashCatalog(of owner: String?) {
        if let owner, let payload = slashCatalogPayloads[owner] {
            lastSlashCatalogPayload = payload
            slashCommands = slashCommandsByOwner[owner] ?? Self.normalizedSlashCatalog(payload)
            slashSubcommands = Self.slashSubcommandMap(payload)
            slashCatalogOwner = owner
        } else {
            slashCommands = Self.builtInSlashCommands
            slashSubcommands = Self.conduitSlashSubcommands
            lastSlashCatalogPayload = nil
            slashCatalogOwner = nil
        }
    }

    func loadSlashCommands() async {
        guard let client else { return }
        let profile = activeProfile
        let sessionID = activeSessionId
        let scope = slashCatalogScope(using: client)
        // Another profile's commands aren't this chat's: a specialist's
        // Bot Chat showed the default profile's list, and kept it when its
        // own read failed (issue 4808). Its profile's last list, else the
        // built-in ones, stand in.
        if slashCatalogOwner != scope.owner { showSlashCatalog(of: scope.owner) }
        slashCatalogAskedOwner = scope.owner
        do {
            let result = try await client.commandsCatalog(sessionId: sessionID, profile: scope.named)
            guard profile == activeProfile, self.client === client,
                  slashCatalogScope(using: client).owner == scope.owner else { return }
            slashCatalogPayloads[scope.owner] = result
            slashCommandsByOwner[scope.owner] = Self.normalizedSlashCatalog(result)
            showSlashCatalog(of: scope.owner)
        } catch {
            // Non-fatal: the chat's profile's last list stays, else the
            // built-in commands; never another profile's.
        }
    }

    /// A chat that opened under another profile than the catalog's (a Bot
    /// Chat after one of the profile in use, or back) reads its own: the
    /// catalog is read on a connect, a return and a profile switch, which
    /// opening a chat is none of (issue 4808).
    func readSlashCatalogIfItIsAnotherProfiles() {
        // Before the first read (a connect's, which waits for this open)
        // there is nothing to replace; a read left for a chat since closed
        // counts as the one shown, as its answer is dropped.
        guard let client, let shown = slashCatalogOwner ?? slashCatalogAskedOwner else { return }
        let owner = slashCatalogScope(using: client).owner
        guard shown != owner else { return }
        // Its profile's last list, if this runtime read one, until its own
        // read lands; the built-in commands otherwise.
        showSlashCatalog(of: owner)
        Task { [weak self] in await self?.loadSlashCommands() }
    }

    /// Re-resolves the slash command list after an in-app App Language
    /// change. Built-in descriptions/categories localize per call; the
    /// server catalog is a stored protocol payload (descriptions are server
    /// data and stay raw), so only the merge is re-run — no refetch.
    /// The next share sheet opened beside Conduit is in it too.
    func appLanguageDidChange() {
        publishShareDraftSettings()
        slashCommandsByOwner = slashCatalogPayloads.mapValues { Self.normalizedSlashCatalog($0) }
        if let payload = lastSlashCatalogPayload {
            slashCommands = Self.normalizedSlashCatalog(payload)
        } else {
            slashCommands = Self.builtInSlashCommands
            slashSubcommands = Self.conduitSlashSubcommands
        }
    }

    func executeSlashCommand(
        _ text: String,
        context: ComposerSubmissionContext? = nil
    ) async {
        let submissionContext = context ?? composerSubmissionContext()
        // Another combined dashboard's chat on screen: run on its own
        // runtime, where its context was captured (the context sheet's
        // Compress Now calls this directly).
        if await onChatRuntime(unreachable: (), { await executeSlashCommand(text, context: submissionContext) }) != nil {
            return
        }
        guard isCurrentComposerSubmission(submissionContext) else { return }
        guard let client,
              let sessionId = activeSessionId,
              let command = Self.parseSlashCommand(text) else { return }

        // Client-side special cases
        switch command.name {
        case "new", "reset", "clear":
            guard !isProfileSwitching, isConnected, !isConnecting else {
                if isProfileSwitching || isConnecting {
                    errorMessage = AppLocalization.string("Wait for the workspace switch to finish before starting a conversation.")
                }
                return
            }
            // The canonical-forever-chat guard for ordinary composer input:
            // attachment-free slash commands arrive HERE, never through
            // sendMessage's reroute, so a bot's canonical chat compacts
            // instead of forking into a scratch session.
            if isCanonicalForeverChatReset(text) {
                cancelChatResumeRestoration()
                appendSlashOutput(
                    AppLocalization.string(
                        "Bot chats never reset, so this one is compacted instead: Hermes carries on from a summary with fresh context, and keeps its memory and skills. For a separate chat, start one in Chats."
                    ),
                    context: submissionContext
                )
                await compressActiveSession(
                    focusTopic: "",
                    legacyCommand: "compact",
                    client: client,
                    sessionID: sessionId,
                    context: submissionContext
                )
                return
            }
            cancelChatResumeRestoration()
            if let created = await createNewSession() {
                tellHermesChatWasReplaced(sessionId, by: created)
            }
            return
        case "branch", "fork":
            guard !isBusy else {
                errorMessage = AppLocalization.string("Stop the active response before branching this conversation.")
                return
            }
            guard !isBranchingChat, !isProfileSwitching else { return }
            guard let assistantMessage = messages.last(where: { $0.isAssistantReply }) else {
                errorMessage = AppLocalization.string("There is no assistant response to branch from yet.")
                return
            }
            guard let messageIndex = messages.firstIndex(where: { $0.id == assistantMessage.id }),
                  messages[...messageIndex].contains(where: { message in
                      guard message.role == .user || message.isAssistantReply else {
                          return false
                      }
                      let content = (message.role == .user ? message.rawContent : nil)
                          ?? message.content
                      return !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  }) else {
                errorMessage = AppLocalization.string("There is no message history to branch from.")
                return
            }
            cancelChatResumeRestoration()
            await branchFromAssistantMessage(assistantMessage.id)
            return
        case "model":
            if command.argument.isEmpty {
                cancelChatResumeRestoration()
                showModelPicker = true
                return
            }
        case "yolo":
            if command.argument.isEmpty {
                cancelChatResumeRestoration()
                await toggleYolo(context: submissionContext)
                return
            }
        case "help":
            cancelChatResumeRestoration()
            appendSlashOutput(Self.formatSlashHelp(), context: submissionContext)
            return
        case "background", "bg", "btw":
            // Hermes' side-agent RPCs (Desktop and TUI parity). Through
            // slash.exec the slash worker prints the answer after the call
            // has returned, so it never reaches the chat. Without text, or
            // on a gateway without the RPCs, the slash path below answers.
            guard !command.argument.isEmpty else { break }
            let kind: SideAgentKind = command.name == "btw" ? .btw : .background
            cancelChatResumeRestoration()
            // Recorded before the start returns: its answer can come first.
            // Kept when the start fails: no answer comes for it, and another
            // start on the session may own the entry by then.
            sideAgentProfilesBySession[sessionId] = submissionContext.profile
            do {
                if let startSideAgent = chatResumeLifecycleOperations.startSideAgent {
                    _ = try await startSideAgent(client, kind, sessionId, command.argument)
                } else {
                    _ = try await client.startSideAgent(kind, sessionId: sessionId, text: command.argument)
                }
                appendSlashOutput(
                    kind == .btw
                        ? AppLocalization.string("Answering from a snapshot of this chat. The answer will appear here.")
                        : AppLocalization.string("Started in the background. The answer will appear here."),
                    context: submissionContext
                )
                return
            } catch where HermesClient.isMissingRPCMethod(error) {
                break
            } catch {
                // Saved for its chat when that left the screen meanwhile.
                if error is CancellationError, !isCurrentComposerSubmission(submissionContext) { return }
                appendSlashOutput(
                    AppLocalization.string("⚠️ Command failed: \(UserFacingError.message(for: error))"),
                    context: submissionContext
                )
                return
            }
        case "steer", "s", "queue", "q":
            _ = await submitSteerOrQueueSlash(name: command.name, argument: command.argument, context: submissionContext)
            return
        case "undo", "retry":
            // Hermes' own clients run these as a revision-fenced rewind
            // (`session.mutate`); slash.exec refuses them. A Hermes without
            // the rewind gets the command through slash.exec, as before.
            cancelChatResumeRestoration()
            guard await rewindLastTurns(
                retry: command.name == "retry",
                argument: command.argument,
                client: client,
                sessionID: sessionId,
                context: submissionContext
            ) else { break }
            return
        case "rollback":
            // Hermes' file checkpoints, which slash.exec refuses: its own
            // clients run `rollback.list|diff|restore` (Desktop's /rollback).
            // A Hermes without them gets the command through slash.exec,
            // whose refusal says so.
            cancelChatResumeRestoration()
            guard await runRollback(argument: command.argument, client: client, sessionID: sessionId, context: submissionContext) else { break }
            return
        case "agents", "tasks":
            // Desktop's /agents: the chat's delegate agents and background
            // processes, which slash.exec refuses for app chats. Here they
            // are the Agents sheet, where each can be stopped.
            cancelChatResumeRestoration()
            showAgentsSheet = true
            return
        case "restart":
            // Hermes' messaging /restart, which slash.exec refuses for app
            // chats: here it's Restart Gateway, asked first in the Gateway
            // sheet, which then shows how the restart goes (issue 4292).
            // With no restart to offer (none signed in, or one already
            // under way) the sheet opens on its state. A quick command of
            // the user's own named restart goes to Hermes, which runs it.
            guard !Self.isUsersOwnCommand("restart", in: slashCommands) else { break }
            cancelChatResumeRestoration()
            guard farChatDashboardIDInScope == nil else {
                // Another combined dashboard's chat: the Gateway sheet and
                // its restart are the dashboard on screen's, not this
                // chat's, so nothing is asked here.
                appendSlashOutput(
                    AppLocalization.string("This chat is on another dashboard. Switch to it to restart its gateway."),
                    context: submissionContext
                )
                return
            }
            gatewaySheetAsksRestart = canRestartGateway
            showGatewaySheet = true
            return
        case "stop":
            // Desktop's /stop: the running reply, then this chat's
            // background processes (`process.stop`, what Hermes' own /stop
            // means).
            cancelChatResumeRestoration()
            await stopReplyAndBackgroundProcesses(client: client, sessionID: sessionId, context: submissionContext)
            return
        case "reload-mcp", "reload_mcp":
            // Hermes' own clients run these through their own verbs;
            // slash.exec refuses both. A Hermes without the verb gets the
            // command through slash.exec, whose refusal says what to use.
            cancelChatResumeRestoration()
            guard await reloadMCPServers(
                argument: command.argument,
                client: client,
                sessionID: sessionId,
                context: submissionContext
            ) else { break }
            return
        case "reload-skills", "reload_skills":
            cancelChatResumeRestoration()
            guard await reloadSkills(client: client, sessionID: sessionId, context: submissionContext) else { break }
            return
        case "reload":
            // Hermes 0.23.6 spells the two `/reload mcp` and `/reload skills`;
            // they run as above. Bare `/reload` (the terminal's .env) is Hermes'.
            guard let reload = Self.reloadSubcommand(command.argument) else { break }
            cancelChatResumeRestoration()
            if reload.verb == "mcp" {
                guard await reloadMCPServers(
                    argument: reload.rest,
                    client: client,
                    sessionID: sessionId,
                    context: submissionContext
                ) else { break }
            } else {
                guard await reloadSkills(client: client, sessionID: sessionId, context: submissionContext) else { break }
            }
            return
        case "compress", "compact":
            // Dedicated `session.compress` RPC (upstream Desktop parity). Must
            // not ride the generic slash path: compression legitimately
            // outlives the request timeout, and the gateway rejects it while
            // a turn runs (4009), so unlike `branch` there is no busy guard —
            // the gateway's own answer is the accurate one.
            guard !isBranchingChat, !isProfileSwitching else { return }
            cancelChatResumeRestoration()
            await compressActiveSession(
                focusTopic: command.argument,
                legacyCommand: command.cleaned,
                client: client,
                sessionID: sessionId,
                context: submissionContext
            )
            return
        default:
            break
        }

        // Server-side execution
        cancelChatResumeRestoration()
        do {
            let result = try await executeGatewaySlash(
                client: client,
                sessionID: sessionId,
                command: command.cleaned,
                context: submissionContext
            )
            guard isCurrentComposerSubmission(submissionContext) else {
                // Its chat left the screen while Hermes ran it: what it
                // printed is saved for that chat (issue 3394); nothing it
                // would send or put in the composer runs.
                if let output = Self.printedSlashOutput(result) {
                    appendSlashOutput(output, context: submissionContext)
                }
                return
            }
            await handleSlashResult(
                result,
                depth: 0,
                aliasArgument: command.argument,
                client: client,
                sessionID: sessionId,
                context: submissionContext
            )
            // A goal, loop or heartbeat set or changed: the dock above the
            // composer shows it without waiting for Hermes' update.
            if Self.sessionControlCommands.contains(command.name) {
                await refreshSessionControl(for: sessionId)
            }
            // A typed `/approvals <mode>` wrote the profile's mode: the chip
            // and the Model sheet take it now (the gateway listener sends no
            // session info for it).
            if command.name == "approvals", !command.argument.isEmpty {
                await readApprovalModeAfterCommand(client: client, sessionID: sessionId)
            }
        } catch {
            // A failure after its chat left the screen is saved for that
            // chat too (appendSlashOutput's stale-context branch); a
            // cancelled command has nothing to say.
            if error is CancellationError, !isCurrentComposerSubmission(submissionContext) { return }
            appendSlashOutput(Self.slashFailureNote(command: command.name, error: error), context: submissionContext)
        }
    }

    /// What a slash result prints, as `handleSlashResult` shows it: an
    /// `exec`, `plugin` or unknown type's output, a `prefill`'s notice, a
    /// targetless `alias`'s output. Nil for what it would send, put in the
    /// composer or run.
    static func printedSlashOutput(_ result: AnyCodable) -> String? {
        let obj = result.objectValue ?? [:]
        let type = obj["type"]?.stringValue ?? ""
        let output = obj["output"]?.stringValue ?? obj["message"]?.stringValue ?? obj["notice"]?.stringValue ?? ""
        let printed: String
        switch type {
        case "send", "skill":
            return nil
        case "prefill":
            printed = obj["notice"]?.stringValue ?? ""
        case "alias":
            let target = obj["target"]?.stringValue ?? obj["command"]?.stringValue ?? obj["name"]?.stringValue ?? ""
            printed = target.isEmpty ? output : ""
        default:
            printed = output
        }
        return printed.isEmpty ? nil : printed
    }

    /// What a failed slash command shows. Hermes' `unsupported_command` is
    /// a refusal by design, not a failure: it says so in words, with the
    /// alternative Hermes names (`data.detail`) when it has one.
    static func slashFailureNote(command: String, error: Error) -> String {
        if let rejection = error as? RpcError, rejection.reason == "unsupported_command" || rejection.message == "unsupported_command" {
            let refusal = AppLocalization.string("Hermes doesn't run /\(command) for Conduit chats.")
            guard let detail = rejection.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty else {
                return refusal
            }
            return "\(refusal)\n\(detail)"
        }
        return AppLocalization.string("⚠️ Command failed: \(UserFacingError.message(for: error))")
    }

    /// A sent message's Edit and resend (issue 1420): takes it back, with
    /// everything after it, and puts its words back in the composer ahead
    /// of whatever is typed there, its "Replying to" chip too.
    /// `confirmedLaterTurns`: the user agreed to lose the messages after it;
    /// without that, Hermes' history having any (another device's) stops it.
    func editAndResend(_ message: ChatMessage, confirmedLaterTurns: Bool) async {
        // On the chat's own runtime: another combined dashboard's chat
        // opened in place acts there (AppState+FarChat.swift).
        if await onChatRuntime(unreachable: (), { await self.editAndResend(message, confirmedLaterTurns: confirmedLaterTurns) }) != nil { return }
        let context = composerSubmissionContext()
        guard message.role == .user, isCurrentComposerSubmission(context),
              let client, let sessionID = activeSessionId else { return }
        cancelChatResumeRestoration()
        guard await rewindLastTurns(
            retry: false,
            argument: "",
            editing: message,
            editingConfirmsLaterTurns: confirmedLaterTurns,
            client: client,
            sessionID: sessionID,
            context: context
        ) else {
            appendSlashOutput(
                AppLocalization.string("This Hermes can't take a message back. Update Hermes to edit and resend."),
                context: context
            )
            return
        }
    }

    /// The turn in `snapshot` that `message` shows: by its row id when the
    /// transcript has it, else by its words, counting the same words sent
    /// later so a repeated message finds its own turn. Nil when the
    /// snapshot doesn't hold it.
    static func rewindTurn(
        for message: ChatMessage,
        in transcript: [ChatMessage],
        snapshot: SessionRewindSnapshot
    ) -> SessionRewindSnapshot.Turn? {
        if let rowID = message.rowId {
            return snapshot.turns.first { $0.rowID == rowID }
        }
        func words(_ text: String?) -> String? {
            text?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let index = transcript.firstIndex(where: { $0.id == message.id }),
              let sent = words(message.rawContent ?? message.content), !sent.isEmpty else { return nil }
        let sentLater = transcript[(index + 1)...].filter {
            $0.role == .user && words($0.rawContent ?? $0.content) == sent
        }.count
        let matching = snapshot.turns.filter { words($0.text) == sent }
        guard matching.count > sentLater else { return nil }
        return matching[matching.count - 1 - sentLater]
    }

    /// `/undo [N]` takes back the last N user turns and everything after
    /// them, and puts the oldest one back in the composer; `/retry` takes
    /// back the last one and sends it again; `editing` takes back that
    /// message and everything after it (Edit and resend). Hermes' `_rewind`
    /// (hermes_cli/gateway_chat_commands.py): the target comes from the
    /// same `session.resume` snapshot whose fences the rewind presents.
    /// `hermes dashboard` has no `session.mutate`: there the client takes
    /// the turns back with Hermes' own `/undo N` (HermesClient.rewindSession).
    /// False when the gateway's listener has no `session.mutate`.
    private func rewindLastTurns(
        retry: Bool,
        argument: String,
        editing: ChatMessage? = nil,
        editingConfirmsLaterTurns: Bool = false,
        client: HermesClient,
        sessionID: String,
        context: ComposerSubmissionContext
    ) async -> Bool {
        let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        let turnCount: Int
        if retry || editing != nil || trimmed.isEmpty {
            turnCount = 1
        } else if let count = Int(trimmed), count > 0 {
            turnCount = count
        } else {
            appendSlashOutput(
                AppLocalization.string("Usage: /undo [N]. Takes back your last N messages and Hermes' replies, and puts the oldest back in the composer."),
                context: context
            )
            return true
        }
        guard !isBusy else {
            appendSlashOutput(AppLocalization.string("Wait for the reply to finish, or /stop it, then try again."), context: context)
            return true
        }
        guard !isRewindingTurns else {
            appendSlashOutput(AppLocalization.string("Still taking a message back. Try again in a moment."), context: context)
            return true
        }
        isRewindingTurns = true
        // Not reset here: a refusal an older rewind still owes (its /retry
        // send was out when this one started) is this one's to report.
        shownChat.rewindGeneration &+= 1
        let generation = shownChat.rewindGeneration
        // Held through the reopen, not only the rewind (issue 2381): a
        // second rewind started meanwhile would reopen the chat over this
        // one's notes, and its own refusal would land in a transcript this
        // reopen replaces. Every other way out ends it here.
        defer {
            // A rewind started after this one's reopen (during /retry's
            // send) owns the flags now.
            let owned = shownChat.rewindGeneration == generation
            // Only a refusal in this rewind's own chat: one an older
            // rewind in another chat still owed isn't this one's to say.
            let refusedSlashPrompt = owned && slashPromptRefusedDuringRewindIn.map { refusedIn in
                composerSessionIDsAreEquivalent(context.sessionID, refusedIn)
                    || composerSessionIDsAreEquivalent(context.durableSessionID, refusedIn)
            } == true
            if owned {
                slashPromptRefusedDuringRewindIn = nil
                isRewindingTurns = false
            }
            // Last, after the reopen and the rewind's own note, and only
            // in the chat it ran in (or the one its reopen opened for it).
            let current = composerSubmissionContext()
            if refusedSlashPrompt,
               composerSessionIDsAreEquivalent(context.sessionID, current.sessionID)
                || composerSessionIDsAreEquivalent(context.durableSessionID, current.sessionID) {
                appendSlashOutput(AppLocalization.string("A command's message wasn't sent while a message was being taken back. Run the command again."))
            }
        }
        let nothingToRewind = retry
            ? AppLocalization.string("There's no message to retry.")
            : editing != nil
            ? AppLocalization.string("Couldn't find that message in the chat's history. Open the chat again, then try once more.")
            : AppLocalization.string("There's no message to undo.")
        let receipt: SessionRewindReceipt
        let target: SessionRewindSnapshot.Turn
        // Edit and resend on an earlier message takes later turns back too.
        var takesLaterTurns = false
        // Where the words taken back go: the chat this ran in, even if
        // another opens while the rewind runs.
        let editDraftKey = durableComposerDraftKeyOnScreen
        let editDashboardID = activeDashboardID
        let editAuthorName = conversationAgentIdentity.name
        // A bot chat's transcript lives in the bot profile's store; any
        // other chat's in the workspace's, which needs no profile.
        let profile = botScopeProfile(forSessionIDs: [sessionID], workspaceProfile: activeProfile)
        // Hermes' resume finds a chat by its stored id, never by the
        // runtime id `hermes dashboard` gives the open chat: read by that,
        // the snapshot was "session not found" there (App Store review of
        // build 259). On the gateway's own listener the two are the same.
        let storedSessionID = context.durableSessionID ?? sessionID
        do {
            // From the snapshot to the rewind, nothing else is sent in this
            // app (composerIsEnabled, sendMessage): a send between them
            // would be the turn the dashboard's `/undo N` counted.
            let readSnapshot = { [chatResumeLifecycleOperations] () async throws -> SessionRewindSnapshot in
                if let rewindSnapshot = chatResumeLifecycleOperations.rewindSnapshot {
                    return try await rewindSnapshot(client, storedSessionID)
                }
                return try await client.rewindSnapshot(sessionId: storedSessionID, profile: profile)
            }
            let snapshot = try await readSnapshot()
            guard isCurrentComposerSubmission(context) else { return true }
            if let editing {
                guard let turn = Self.rewindTurn(for: editing, in: messages, snapshot: snapshot) else {
                    appendSlashOutput(
                        AppLocalization.string("Couldn't find that message in the chat's history. Open the chat again, then try once more."),
                        context: context
                    )
                    return true
                }
                target = turn
                takesLaterTurns = turn != snapshot.turns.last
                // Messages after it that the user wasn't asked about (sent
                // from another device since): nothing is taken back. The
                // chat loads them, so the next Edit and resend asks.
                if takesLaterTurns, !editingConfirmsLaterTurns {
                    let reopened = await openSessionOutcome(context.durableSessionID ?? sessionID)
                    guard reopened != .superseded else { return true }
                    let current = composerSubmissionContext()
                    guard composerSessionIDsAreEquivalent(context.sessionID, current.sessionID)
                        || composerSessionIDsAreEquivalent(context.durableSessionID, current.sessionID) else { return true }
                    appendSlashOutput(
                        AppLocalization.string("This chat has newer messages. Try Edit and resend again to see what it takes back."),
                        context: current
                    )
                    return true
                }
            } else {
                guard snapshot.turns.count >= turnCount else {
                    appendSlashOutput(nothingToRewind, context: context)
                    return true
                }
                target = snapshot.turns[snapshot.turns.count - turnCount]
            }
            // Refused before anything is taken back, as Hermes does.
            if retry, target.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                appendSlashOutput(AppLocalization.string("/retry can only send a text message again."), context: context)
                return true
            }
            // Edit and resend has nothing to put back for a turn whose words
            // aren't text alone (a clip line Hermes wrote, #4698), so it
            // takes nothing back either (#4762's review).
            if editing != nil, target.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                appendSlashOutput(AppLocalization.string("Only a typed message can be edited and sent again."), context: context)
                return true
            }
            // `hermes dashboard`'s `/undo N` has no fence: N is counted in
            // the snapshot (issue 2431). The turns are read again just
            // before it, so a chat another writer moved meanwhile (another
            // device, a hidden follow-up, a call or a Shortcut's send) is
            // refused, as the session authority refuses a moved one, rather
            // than losing turns nobody named.
            if !client.speaksSessionAuthority {
                let live = try await readSnapshot()
                guard isCurrentComposerSubmission(context) else { return true }
                guard live.turns.map(\.rowID) == snapshot.turns.map(\.rowID) else {
                    appendSlashOutput(
                        AppLocalization.string("This chat changed while the message was being taken back, so nothing was taken back. Try again."),
                        context: context
                    )
                    return true
                }
            }
            if let rewindSession = chatResumeLifecycleOperations.rewindSession {
                receipt = try await rewindSession(client, sessionID, target.rowID, snapshot)
            } else {
                receipt = try await client.rewindSession(
                    sessionId: sessionID,
                    targetMessageID: target.rowID,
                    snapshot: snapshot,
                    profile: profile
                )
            }
        } catch where HermesClient.isMissingRPCMethod(error) {
            return false
        } catch {
            appendSlashOutput(
                editing != nil
                    ? Self.editFailureNote(error: error)
                    : Self.rewindFailureNote(command: retry ? "retry" : "undo", error: error),
                context: context
            )
            return true
        }
        guard receipt.rewoundCount > 0 else {
            appendSlashOutput(nothingToRewind, context: context)
            return true
        }
        let sent = receipt.text ?? target.text ?? ""
        // What goes back to the user: a call's request without what it
        // carried for Hermes. /retry sends all of it again.
        let text = VoicePromptText.shown(sent)
        // /undo never touches files: Hermes names the files the undone
        // turns changed and the /rollback that restores them. Read now,
        // before the chat opens again, so no wait comes between that and
        // the words going back.
        let filesLine: String?
        if retry || editing != nil {
            filesLine = nil
        } else if let named = receipt.filesLine {
            filesLine = named
        } else {
            filesLine = await undoRollbackHint(client: client, sessionID: sessionID, target: target, profile: profile)
        }
        // Taken back on Hermes: Edit and resend's words go back now, into
        // their own chat's draft, whatever happens to the reopen below.
        if editing != nil, !text.isEmpty {
            putRewoundTextBack(text, key: editDraftKey, dashboardID: editDashboardID, authorName: editAuthorName)
        }
        // A chat left while the rewind ran keeps an /undo's or /retry's
        // words in its draft, as Edit and resend's.
        func keepWordsInTheirChat() -> Bool {
            if editing == nil, !text.isEmpty {
                putRewoundTextBack(text, key: editDraftKey, dashboardID: editDashboardID, authorName: editAuthorName)
            }
            return true
        }
        // An /undo's or /retry's words go back in the composer; a message
        // that quoted replies gets its quotes back as chips, comments and
        // all, as Edit and resend's does.
        func giveWordsBack() {
            if QuotedMessage.parse(text) != nil {
                putRewoundTextBack(text, key: editDraftKey, dashboardID: editDashboardID, authorName: editAuthorName)
            } else {
                prefillComposer(text)
            }
        }
        // Hermes' files line goes under whichever note the /undo ends with.
        func withFilesLine(_ note: String) -> String {
            filesLine.map { "\(note)\n\n\($0)" } ?? note
        }
        // Open the chat again so it shows the shortened transcript.
        guard isCurrentOrAliasedComposerSubmission(context) else { return keepWordsInTheirChat() }
        let reopened = await openSessionOutcome(context.durableSessionID ?? sessionID)
        // Reopened: the composer is free again, for /retry's send too.
        if shownChat.rewindGeneration == generation { isRewindingTurns = false }
        guard reopened != .superseded else { return keepWordsInTheirChat() }
        let current = composerSubmissionContext()
        // Our own open moved the viewport on, so `context` is stale by
        // construction; the rewound chat must still be the one on screen.
        guard composerSessionIDsAreEquivalent(context.sessionID, current.sessionID)
            || composerSessionIDsAreEquivalent(context.durableSessionID, current.sessionID) else { return keepWordsInTheirChat() }
        if reopened == .failed || reopened == .restoreFailed {
            // Taken back, but the chat on screen still shows it: say so,
            // and keep the words (a /retry's too) in the composer.
            appendSlashOutput(
                withFilesLine(text.isEmpty
                    ? AppLocalization.string("Took the message back, but the chat couldn't reload. Open it again to see the change.")
                    : AppLocalization.string("Took the message back, but the chat couldn't reload. Open it again to see the change. The message is in the composer.")),
                context: current
            )
            if !text.isEmpty, editing == nil { giveWordsBack() }
            return true
        }
        if editing != nil {
            appendSlashOutput(
                text.isEmpty
                    ? AppLocalization.string("Took back your message.")
                    : takesLaterTurns
                    ? AppLocalization.string("Took back your message and everything after it. It's in the composer to edit.")
                    : AppLocalization.string("Took back your message. It's in the composer to edit."),
                context: current
            )
            return true
        }
        if retry, !composerIsEnabled {
            // Taken back, but nothing can be sent right now: keep the words.
            appendSlashOutput(
                AppLocalization.string("Took back your last message. It's in the composer to edit."),
                context: current
            )
            giveWordsBack()
            return true
        }
        if retry {
            // Asked for in the composer, but the message didn't leave it now
            // (SentBubbleDrip).
            _ = await SentBubbleDeparture.$isUnderWay.withValue(false) {
                await performComposerSubmission(
                    text: sent,
                    attachments: [],
                    submissionContext: current,
                    onBusy: nil,
                    busyMode: chatBusyInputMode,
                    runsSlashCommands: false
                )
            }
            return true
        }
        guard !text.isEmpty else {
            // A turn that held more than text has nothing to put back.
            appendSlashOutput(
                withFilesLine(turnCount == 1
                    ? AppLocalization.string("Took back your last message.")
                    : AppLocalization.string("Messages taken back: \(turnCount)")),
                context: current
            )
            return true
        }
        appendSlashOutput(
            withFilesLine(turnCount == 1
                ? AppLocalization.string("Took back your last message. It's in the composer to edit.")
                : AppLocalization.string("The oldest is in the composer to edit. Messages taken back: \(turnCount)")),
            context: current
        )
        giveWordsBack()
        return true
    }

    /// `/undo`'s line about files: with checkpoints on and one taken while
    /// the undone turns ran, Hermes names the files they changed and the
    /// `/rollback` that restores them (`rollback.list`'s `undo_hint`, in
    /// Hermes' language). Advisory: nil when Hermes has none, or is older.
    private func undoRollbackHint(
        client: HermesClient,
        sessionID: String,
        target: SessionRewindSnapshot.Turn,
        profile: String?
    ) async -> String? {
        guard let since = target.timestamp else { return nil }
        let params: [String: Any] = ["undo_since": since, "undo_message_id": target.rowID]
        let result: AnyCodable
        do {
            if let rollback = chatResumeLifecycleOperations.rollback {
                result = try await rollback(client, .list, sessionID, params)
            } else {
                result = try await client.rollback(.list, sessionId: sessionID, params: params, profile: profile)
            }
        } catch {
            return nil
        }
        let text = result.objectValue?["undo_hint"]?.objectValue?["text"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    /// `/rollback` (Hermes Desktop's): lists the chat's file checkpoints,
    /// shows one's diff, or restores the working folder (or one file) to
    /// one. A whole restore can take back the turns since, so the chat
    /// opens again to show them gone. False when this Hermes has no
    /// checkpoint verbs, so slash.exec answers.
    private func runRollback(
        argument: String,
        client: HermesClient,
        sessionID: String,
        context: ComposerSubmissionContext
    ) async -> Bool {
        guard let request = RollbackRequest(argument: argument) else {
            appendSlashOutput(Self.rollbackUsage, context: context)
            return true
        }
        if request.method == .restore, request.filePath == nil, isBusy {
            appendSlashOutput(AppLocalization.string("Wait for the reply to finish, or /stop it, then try again."), context: context)
            return true
        }
        let profile = botScopeProfile(forSessionIDs: [sessionID], workspaceProfile: activeProfile)
        let result: AnyCodable
        do {
            if let rollback = chatResumeLifecycleOperations.rollback {
                result = try await rollback(client, request.method, sessionID, request.params)
            } else {
                result = try await client.rollback(request.method, sessionId: sessionID, params: request.params, profile: profile)
            }
        } catch where HermesClient.isMissingRPCMethod(error) {
            return false
        } catch {
            // Saved for its chat when that left the screen meanwhile (issue 3394).
            if error is CancellationError, !isCurrentComposerSubmission(context) { return true }
            appendSlashOutput(Self.slashFailureNote(command: "rollback", error: error), context: context)
            return true
        }
        // What it prints is saved for a chat that left the screen meanwhile
        // (appendSlashOutput's stale-context branch); only a restore's
        // reopen waits for the chat to be on screen.
        let object = result.objectValue ?? [:]
        switch request.method {
        case .list:
            appendSlashOutput(Self.checkpointList(object), context: context)
        case .diff:
            let parts = [object["stat"]?.stringValue, object["diff"]?.stringValue]
                .compactMap { $0?.trimmingCharacters(in: .newlines) }
                .filter { !$0.isEmpty }
            appendSlashOutput(
                parts.isEmpty
                    ? AppLocalization.string("No changes since that checkpoint.")
                    : Self.diffBlock(parts.joined(separator: "\n")),
                context: context
            )
        case .restore:
            let note = Self.restoreNote(object)
            // A whole restore that took turns back: open the chat again so
            // they leave the screen. The note goes under the reloaded
            // transcript, which would otherwise replace it.
            let removed = HermesClient.exactIntValue(object["history_removed"]) ?? 0
            guard object["success"]?.boolValue == true, request.filePath == nil, removed > 0,
                  isCurrentComposerSubmission(context) else {
                appendSlashOutput(note, context: context)
                return true
            }
            let reopened = await openSessionOutcome(context.durableSessionID ?? sessionID)
            guard reopened != .superseded else { return true }
            // Our own open moved the viewport on, so `context` is stale
            // by construction; the restored chat must still be on screen.
            let current = composerSubmissionContext()
            guard composerSessionIDsAreEquivalent(context.sessionID, current.sessionID)
                || composerSessionIDsAreEquivalent(context.durableSessionID, current.sessionID) else { return true }
            appendSlashOutput(
                reopened != .opened
                    ? note + "\n\n" + AppLocalization.string("Open the chat again to see the messages the restore took back.")
                    : note,
                context: current
            )
        }
        return true
    }

    /// A checkpoint's diff as a fenced block, so it draws as code.
    static func diffBlock(_ diff: String) -> String {
        ["```diff", diff, "```"].joined(separator: "\n")
    }

    static var rollbackUsage: String {
        AppLocalization.string("Usage: /rollback [list], /rollback diff <n>, or /rollback <n> [file] [--all]. Restores the files Hermes changed to a checkpoint.")
    }

    /// `rollback.list`'s checkpoints, newest first, numbered as /rollback
    /// takes them.
    static func checkpointList(_ object: [String: AnyCodable]) -> String {
        if object["enabled"]?.boolValue == false {
            return AppLocalization.string("File checkpoints are off for this chat. Turn them on with checkpoints.enabled in Hermes' config.yaml.")
        }
        let rows = object["checkpoints"]?.arrayValue?.compactMap(\.objectValue) ?? []
        guard !rows.isEmpty else {
            return AppLocalization.string("No checkpoints yet for this chat's folder.")
        }
        let lines = rows.enumerated().map { index, row -> String in
            let hash = String((row["hash"]?.stringValue ?? "").prefix(8))
            let parts = [hash, row["timestamp"]?.stringValue ?? "", row["message"]?.stringValue ?? ""]
                .filter { !$0.isEmpty }
            return "\(index + 1). " + parts.joined(separator: "  ")
        }
        return ([AppLocalization.string("Checkpoints, newest first:")] + lines + [
            "",
            AppLocalization.string("Restore with /rollback <n> [file] (add --all to also overwrite your own edits). See the changes with /rollback diff <n>.")
        ]).joined(separator: "\n")
    }

    /// What a restore did: the checkpoint, Hermes' own note (files it left
    /// alone), and how many messages it took back.
    static func restoreNote(_ object: [String: AnyCodable]) -> String {
        guard object["success"]?.boolValue == true else {
            let error = object["error"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return error.isEmpty
                ? AppLocalization.string("The restore didn't go through.")
                : AppLocalization.string("The restore didn't go through: \(error)")
        }
        let hash = String((object["restored_to"]?.stringValue ?? "").prefix(8))
        var lines = [hash.isEmpty
            ? AppLocalization.string("Restored the checkpoint.")
            : AppLocalization.string("Restored checkpoint \(hash).")]
        if let reason = object["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            lines.append(reason)
        }
        if let removedCount = HermesClient.exactIntValue(object["history_removed"]), removedCount > 0 {
            lines.append(AppLocalization.string("Messages taken back from this chat: \(removedCount)"))
        }
        return lines.joined(separator: "\n")
    }

    /// Words taken back in `key`'s draft, ahead of whatever is typed
    /// there, its quotes as their chips, comments and all. The composer
    /// puts them in its field when that chat is on screen, else into the
    /// chat's stored draft, as for a send that didn't go.
    func putRewoundTextBack(_ text: String, key: ComposerDraftKey, dashboardID: UUID?, authorName: String) {
        let reply = ComposerReplyReference.restoring(text, authorName: authorName)
        // Back in the chat on screen, each quote finds its reply again, so
        // a passage's mark shows (issue 4524).
        let onScreen = key == composerDraftKeyOnScreen || key == durableComposerDraftKeyOnScreen
        let replyReference = reply.map { onScreen ? Self.recoveringQuotedReplies($0.reference, sent: text, in: messages) : $0.reference }
        guard let dashboardID else {
            // Restore requests and stored drafts belong to a saved
            // dashboard. A chat is only open on one; without it (tests,
            // a first connection still being saved) the words go in as
            // the draft, the quote as its chip.
            prefillComposer(reply?.message ?? text)
            if let replyReference, canQuoteIntoComposer() {
                composerQuoteRequest = ComposerQuoteRequest(content: .reply(replyReference))
            }
            return
        }
        composerRestoreRequests.append(ComposerRestoreRequest(
            dashboardID: dashboardID,
            key: key,
            draft: ComposerDraft(text: reply?.message ?? text, attachments: [], replyReference: replyReference),
            focuses: true,
            pending: nil
        ))
    }

    /// Edit and resend's refusals: Hermes' words for a rewind, without
    /// naming a slash command the user didn't type.
    static func editFailureNote(error: Error) -> String {
        if let refusal = error as? RpcError, (refusal.reason ?? refusal.message) == "unsupported_command" {
            return AppLocalization.string("This Hermes can't take a message back. Update Hermes to edit and resend.")
        }
        return rewindFailureNote(command: "undo", error: error)
    }

    /// Hermes' rewind refusals in words: a running reply, or a message
    /// compression summarized.
    static func rewindFailureNote(command: String, error: Error) -> String {
        if let refusal = error as? RpcError {
            let reason = refusal.reason ?? refusal.message
            if reason == "session_busy" {
                return AppLocalization.string("Wait for the reply to finish, or /stop it, then try again.")
            }
            if reason == "invalid_params", refusal.detail?.hasPrefix("compacted:") == true {
                return AppLocalization.string("That message was summarized when the chat was compressed, so it can't be taken back.")
            }
        }
        return slashFailureNote(command: command, error: error)
    }

    static let composerRoutedSlashNames: Set<String> = ["steer", "s", "queue", "q"]

    /// Hermes' slash.exec refuses /steer and /queue for a chat like this one;
    /// they are the composer's own Steer and Queue, for this message.
    /// What a typed /steer or /queue sends, the queue command it runs
    /// (`/queue list`, `rm N`, …), or the note it answers with instead (its
    /// usage): the chat on screen's composer and a kept chat's take it the
    /// same way.
    enum SteerOrQueueSlash: Equatable {
        case message(String)
        case note(String)
        case queue(QueueSlashPlan)
    }

    /// Hermes' `/queue` management, read as its own clients read it
    /// (ui-tui `queueSlash.ts`, the classic CLI), run on the chat's queue
    /// with the dock's own verbs. The desktop runs the same words
    /// (queueSlash.ts).
    enum QueueSlashPlan: Equatable {
        case list
        case clear
        case remove(Int)
        case edit(Int, String)
        case move(Int, Int)
        case usage(String)
    }

    static func steerOrQueueMessage(name: String, argument rawArgument: String) -> SteerOrQueueSlash {
        let argument = rawArgument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name == "steer" || name == "s" else { return queueSlash(argument) }
        return argument.isEmpty
            ? .note(AppLocalization.string("Usage: /steer <message>. Sends the message into the running reply without stopping it."))
            : .message(argument)
    }

    static var queueSlashUsage: String {
        AppLocalization.string("Usage: /queue [add] <message> | /queue list | /queue edit N <message> | /queue rm N | /queue clear")
    }

    /// A `/queue` argument: a bare `/queue` lists the queue, as Hermes'
    /// clients do; `list`, `clear`, `rm N`, `edit N <words>` and `move A B`
    /// are its management words, and anything else (a verb whose argument
    /// isn't a number included: `/queue list the files`) is a message.
    private static func queueSlash(_ argument: String) -> SteerOrQueueSlash {
        guard !argument.isEmpty else { return .queue(.list) }
        let words = argument.split(whereSeparator: \.isWhitespace).map(String.init)
        let verb = words[0].lowercased()
        let rest = argument.dropFirst(words[0].count).trimmingCharacters(in: .whitespacesAndNewlines)
        let index: (String?) -> Int? = { token in
            guard let token, !token.isEmpty, token.allSatisfy(\.isASCII), token.allSatisfy(\.isNumber) else { return nil }
            return Int(token)
        }
        let enqueue = SteerOrQueueSlash.message(argument)
        switch verb {
        case "add":
            return rest.isEmpty
                ? .queue(.usage(AppLocalization.string("Usage: /queue [add] <message>. Sends the message as the next turn once the running reply finishes.")))
                : .message(rest)
        case "list", "ls", "show":
            return rest.isEmpty ? .queue(.list) : enqueue
        case "clear":
            return rest.isEmpty ? .queue(.clear) : enqueue
        case "edit", "set":
            let usage = SteerOrQueueSlash.queue(.usage(AppLocalization.string("Usage: /queue edit <number> <new message>")))
            guard words.count > 1 else { return usage }
            guard let number = index(words[1]) else { return enqueue }
            let text = rest.dropFirst(words[1].count).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? usage : .queue(.edit(number, text))
        case "rm", "remove", "delete", "del", "pop":
            let usage = SteerOrQueueSlash.queue(.usage(AppLocalization.string("Usage: /queue rm <number>")))
            guard words.count > 1 else { return usage }
            guard let number = index(words[1]) else { return enqueue }
            return words.count == 2 ? .queue(.remove(number)) : usage
        case "move":
            let usage = SteerOrQueueSlash.queue(.usage(AppLocalization.string("Usage: /queue move <from> <to>")))
            guard words.count > 1 else { return usage }
            guard let from = index(words[1]) else { return enqueue }
            guard words.count == 3, let to = index(words[2]) else { return usage }
            return .queue(.move(from, to))
        default:
            return enqueue
        }
    }

    /// Runs a `/queue` management plan on `store` (the open chat's queue, or
    /// a kept chat's) with its dock's own verbs, and says what it did. An
    /// action that didn't take says why, as the dock's notice would.
    func runQueueSlash(
        _ plan: QueueSlashPlan,
        store: AuthorityQueueStore,
        cancel: (QueuedPrompt) async -> Bool,
        cancelAll: ([QueuedPrompt]) async -> Int,
        edit: (QueuedPrompt, String) async -> Bool
    ) async -> String {
        if case .usage(let usage) = plan { return usage }
        let rows = store.queued
        let clip: (String) -> String = { text in
            let flat = VoicePromptText.shown(BotMentions.strippingAnnotation(text)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return flat.count > 80 ? String(flat.prefix(80)) + "…" : flat
        }
        let notFound: (Int) -> String = { index in
            AppLocalization.string("Queue item \(String(index)) not found. Messages waiting: \(String(rows.count))")
        }
        let readOnly = AppLocalization.string("This server shows the gateway’s queue but can’t change it. Change it in the Webapp or Hermes Desktop.")
        /// The dock is already changing this row: the command waits its turn.
        let busy: (Int) -> String = { index in
            AppLocalization.string("Queue item \(String(index)) is already being changed. Try again in a moment.")
        }
        /// Why Hermes didn't take the change: its own notice, else unreachable.
        func refusal() -> String {
            defer { store.notice = nil }
            return store.notice ?? AppLocalization.string("Hermes couldn't be reached. Check the queue before you try again.")
        }
        switch plan {
        case .usage(let usage):
            return usage
        case .list:
            guard !rows.isEmpty else { return AppLocalization.string("Nothing is queued.") + " " + Self.queueSlashUsage }
            let lines = rows.enumerated().map { "\($0.offset + 1). \(clip($0.element.text))" }
            return ([AppLocalization.string("Queued (\(String(rows.count))):")] + lines).joined(separator: "\n")
        case .clear:
            guard !rows.isEmpty else { return AppLocalization.string("Nothing is queued.") }
            if store.readOnly { return readOnly }
            // A row the dock is already changing is left to it, and named.
            let busyIDs = rows.map(\.admissionID).filter { store.working.contains($0) }
            let free = rows.filter { !store.working.contains($0.admissionID) }
            store.notice = nil
            // One batch, pinned to this chat even if the person switches away.
            let removed = free.isEmpty ? 0 : await cancelAll(free)
            var lines = [AppLocalization.string("Removed from the queue: \(String(removed))")]
            if removed < free.count { lines.append(refusal()) }
            // Numbered as `/queue list` numbers the queue now, so `rm N` finds the same row.
            let left = store.queued.map(\.admissionID)
            lines += busyIDs.compactMap { id in left.firstIndex(of: id).map { busy($0 + 1) } }
            return lines.joined(separator: "\n")
        case .remove(let index):
            guard rows.indices.contains(index - 1) else { return notFound(index) }
            if store.readOnly { return readOnly }
            let row = rows[index - 1]
            if store.working.contains(row.admissionID) { return busy(index) }
            store.notice = nil
            guard await cancel(row) else { return refusal() }
            return AppLocalization.string("Removed queue item \(String(index)): \(clip(row.text))")
        case .edit(let index, let text):
            guard rows.indices.contains(index - 1) else { return notFound(index) }
            if store.readOnly { return readOnly }
            let row = rows[index - 1]
            guard row.canEdit else {
                return AppLocalization.string("Hermes can’t edit queue item \(String(index)). Remove it and queue the new words instead.")
            }
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard words != AuthorityQueueAlternates.shown(row).trimmingCharacters(in: .whitespacesAndNewlines) else {
                return AppLocalization.string("Queue item \(String(index)) already says that.")
            }
            if store.working.contains(row.admissionID) { return busy(index) }
            store.notice = nil
            guard await edit(row, words) else { return refusal() }
            return AppLocalization.string("Updated queue item \(String(index)). It moves to the back of the line: \(clip(text))")
        case .move(let from, let to):
            guard rows.indices.contains(from - 1) else { return notFound(from) }
            guard rows.indices.contains(to - 1) else { return notFound(to) }
            return AppLocalization.string("Hermes runs queued messages in the order they were sent, so one can’t be moved. Edit or remove it instead.")
        }
    }

    func submitSteerOrQueueSlash(
        name: String,
        argument rawArgument: String,
        context submissionContext: ComposerSubmissionContext
    ) async -> Bool {
        cancelChatResumeRestoration()
        let isSteer = name == "steer" || name == "s"
        let message: String
        switch Self.steerOrQueueMessage(name: name, argument: rawArgument) {
        case .note(let note):
            appendSlashOutput(note, context: submissionContext)
            return true
        case .queue(let plan):
            let note = await runQueueSlash(
                plan,
                store: authorityQueue,
                cancel: { await self.cancelQueuedPrompt($0) },
                cancelAll: { await self.cancelQueuedPrompts($0) },
                edit: { await self.editQueuedPrompt($0, text: $1) }
            )
            appendSlashOutput(note, context: submissionContext)
            return true
        case .message(let words):
            message = words
        }
        // The message goes as typed: `/steer /compact` steers with that text
        // rather than running it as a command.
        return await performComposerSubmission(
            text: message,
            attachments: [],
            submissionContext: submissionContext,
            onBusy: nil,
            busyMode: isSteer ? .steer : .queue,
            runsSlashCommands: false
        )
    }

    private func stopReplyAndBackgroundProcesses(
        client: HermesClient,
        sessionID: String,
        context: ComposerSubmissionContext
    ) async {
        var lines: [String] = []
        // A failed interrupt has already said so; it isn't "nothing running".
        var replyMayStillRun = false
        var sessionID = sessionID
        var context = context
        if isBusy {
            if await cancelCurrent() {
                lines.append(AppLocalization.string("Stopped the reply."))
            } else {
                replyMayStillRun = true
            }
            // Cancelling can re-key a reaped runtime; stop the current one.
            guard let currentContext = currentComposerSubmissionContextIfOwnedAndAliased(context) else { return }
            context = currentContext
            sessionID = currentContext.sessionID ?? sessionID
        }
        do {
            let stoppedCount: Int
            if let stopProcesses = chatResumeLifecycleOperations.stopProcesses {
                stoppedCount = try await stopProcesses(client, sessionID)
            } else {
                stoppedCount = try await client.stopProcesses(sessionId: sessionID)
            }
            if stoppedCount > 0 {
                lines.append(AppLocalization.string("Background processes stopped: \(stoppedCount)"))
            } else if lines.isEmpty, !replyMayStillRun {
                lines.append(AppLocalization.string("Nothing was running."))
            }
        } catch where HermesClient.isMissingRPCMethod(error) {
            if lines.isEmpty, !replyMayStillRun { lines.append(AppLocalization.string("Nothing was running.")) }
        } catch {
            lines.append(AppLocalization.string("⚠️ Command failed: \(UserFacingError.message(for: error))"))
        }
        guard !lines.isEmpty else { return }
        appendSlashOutput(lines.joined(separator: "\n"), context: context)
    }

    /// `/reload mcp now` as ("mcp", "now"), `/reload skills` as ("skills", ""):
    /// Hermes 0.23.6's spelling of `/reload-mcp` and `/reload-skills`. Nil
    /// for anything else after `/reload`.
    static func reloadSubcommand(_ argument: String) -> (verb: String, rest: String)? {
        let words = argument.split(whereSeparator: \.isWhitespace)
        guard let first = words.first?.lowercased(), first == "mcp" || first == "skills" else { return nil }
        return (first, words.dropFirst().joined(separator: " "))
    }

    /// The words after `/reload-mcp` that go ahead without asking first,
    /// as in Hermes' own clients. `always` also stops Hermes asking again
    /// where Hermes keeps that setting (`hermes dashboard`, and the session
    /// authority since Hermes 1.0.4).
    static let mcpReloadConfirmWords: Set<String> = ["now", "yes", "once", "approve", "always"]

    /// `/reload-mcp` through `reload.mcp`. Bare, Hermes may ask first: its
    /// words say so, plus how to go ahead when they don't. False when this
    /// Hermes has no `reload.mcp`, so slash.exec answers instead.
    private func reloadMCPServers(
        argument: String,
        client: HermesClient,
        sessionID: String,
        context: ComposerSubmissionContext
    ) async -> Bool {
        let word = argument.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let confirm = Self.mcpReloadConfirmWords.contains(word)
        let always = word == "always"
        let note: String
        do {
            let outcome: MCPReloadOutcome
            if let reloadMCP = chatResumeLifecycleOperations.reloadMCP {
                outcome = try await reloadMCP(client, sessionID, confirm, always)
            } else {
                outcome = try await client.reloadMCP(sessionId: sessionID, confirm: confirm, always: always)
            }
            note = Self.mcpReloadNote(outcome)
        } catch where HermesClient.isMissingRPCMethod(error) {
            return false
        } catch {
            if error is CancellationError, !isCurrentComposerSubmission(context) { return true }
            note = Self.mcpReloadFailureNote(error)
        }
        // Saved for its chat when that left the screen meanwhile (issue 3394).
        appendSlashOutput(note, context: context)
        return true
    }

    static func mcpReloadNote(_ outcome: MCPReloadOutcome) -> String {
        guard outcome.needsConfirmation else {
            let reloaded: String
            if let message = outcome.message {
                reloaded = message
            } else {
                reloaded = outcome.deferredForChat
                    ? AppLocalization.string("MCP servers reloaded. This chat takes the change once its reply finishes.")
                    : AppLocalization.string("MCP servers reloaded.")
            }
            // A reload that applied can still leave servers out (issue 3695).
            guard !outcome.unavailable.isEmpty else { return reloaded }
            let names = outcome.unavailable.joined(separator: ", ")
            return reloaded + "\n" + AppLocalization.string("These MCP servers didn't connect: \(names)")
        }
        let goAhead = AppLocalization.string("Send /reload-mcp now to reload.")
        guard let message = outcome.message else { return goAhead }
        // Hermes' dashboard already says which words go ahead (`/reload mcp now`
        // since Hermes 0.23.6, which Conduit runs too).
        let saysHow = message.contains("/reload-mcp now") || message.contains("/reload mcp now")
        return saysHow ? message : message + "\n" + goAhead
    }

    /// A reload in which nothing took effect because servers didn't connect
    /// (`mcp_servers_unavailable`, "did not connect: a, b") names them.
    static func mcpReloadFailureNote(_ error: Error) -> String {
        if let refusal = error as? RpcError,
           refusal.reason == "mcp_servers_unavailable" || refusal.message == "mcp_servers_unavailable" {
            let detail = refusal.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let names = detail.replacingOccurrences(of: "^did not connect:\\s*", with: "", options: .regularExpression)
            if !names.isEmpty {
                return AppLocalization.string("Nothing reloaded: these MCP servers didn't connect: \(names)")
            }
        }
        return slashFailureNote(command: "reload-mcp", error: error)
    }

    /// `/reload-skills` through `skills.reload`, then the suggestions read
    /// Hermes' catalog again so new skill commands show. False when this
    /// Hermes has no `skills.reload`, so slash.exec answers instead.
    private func reloadSkills(
        client: HermesClient,
        sessionID: String,
        context: ComposerSubmissionContext
    ) async -> Bool {
        let note: String
        var reloaded = false
        do {
            let output: String
            if let reloadSkills = chatResumeLifecycleOperations.reloadSkills {
                output = try await reloadSkills(client, sessionID)
            } else {
                output = try await client.reloadSkills(sessionId: sessionID)
            }
            reloaded = true
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            note = trimmed.isEmpty ? AppLocalization.string("Skills reloaded.") : trimmed
        } catch where HermesClient.isMissingRPCMethod(error) {
            return false
        } catch {
            if error is CancellationError, !isCurrentComposerSubmission(context) { return true }
            note = Self.slashFailureNote(command: "reload-skills", error: error)
        }
        // Saved for its chat when that left the screen meanwhile (issue 3394).
        appendSlashOutput(note, context: context)
        if reloaded { await loadChatResumeSlashCommands() }
        return true
    }

    func executeGatewaySlash(
        client: HermesClient,
        sessionID: String,
        command: String,
        context: ComposerSubmissionContext? = nil
    ) async throws -> AnyCodable {
        do {
            if let executeSlash = chatResumeLifecycleOperations.executeSlash {
                return try await executeSlash(client, sessionID, command)
            }
            return try await client.executeSlash(sessionId: sessionID, command: command)
        } catch {
            if let context {
                guard isCurrentComposerSubmission(context) else { throw error }
            }
            // Only a gateway answer (`RpcError`) means slash.exec declined to
            // run the command. A timeout or dropped connection may mean it IS
            // running, and re-sending it through command.dispatch could run a
            // skill or plugin twice.
            guard let rejection = error as? RpcError else { throw error }
            // `command` arrives already stripped of its leading slash (the
            // `cleaned` form, or an alias target), so re-slash it before
            // parsing: `parseSlashCommand` only accepts `/`-prefixed text,
            // and a nil parse here rethrew slash.exec's own error instead of
            // falling back — skill commands answer slash.exec with "skill
            // command: use command.dispatch for /<name>" (#244).
            guard let parsed = Self.parseSlashCommand("/" + command) else { throw error }
            do {
                if let dispatchCommand = chatResumeLifecycleOperations.dispatchCommand {
                    return try await dispatchCommand(
                        client,
                        sessionID,
                        parsed.name,
                        parsed.argument
                    )
                }
                return try await client.dispatchCommand(sessionId: sessionID, name: parsed.name, arg: parsed.argument)
            } catch {
                // A command in the hidden set may still be the user's own
                // quick command (or a plugin command) of that name, which
                // command.dispatch runs first. The cached catalog may be stale
                // or missing, so dispatch, not the catalog, decides. Its
                // "not a quick/…" error means none ran; then slash.exec's
                // refusal is the real answer. A quick command's own failure is
                // also a 4018, so the message, not the code, tells them apart.
                if Self.slashCommandsWithoutConduitRoute.contains(parsed.name) {
                    if Self.isUnknownDispatchCommand(error) { throw rejection }
                    throw error
                }
                // When slash.exec pointed at command.dispatch, dispatch's own
                // failure is the real one. Otherwise slash.exec's rejection
                // (session busy, not found, …) is the meaningful error, not
                // dispatch's generic "not a quick/plugin/skill command".
                if rejection.message.contains("command.dispatch") { throw error }
                throw rejection
            }
        }
    }

    /// `command.dispatch`'s "not a quick/plugin/bundle/skill command" answer:
    /// no quick, plugin, bundle or skill command ran. Hermes main spells it
    /// exactly that way (`tui_gateway/methods_tools.py`); a quick command's own
    /// failure is also a 4018, so match the message, not the code.
    private static func isUnknownDispatchCommand(_ error: Error) -> Bool {
        (error as? RpcError)?.message.hasPrefix("not a quick/plugin") == true
    }

    func handleSlashResult(
        _ result: AnyCodable,
        depth: Int,
        aliasArgument: String,
        client: HermesClient,
        sessionID: String,
        context: ComposerSubmissionContext
    ) async {
        guard isCurrentComposerSubmission(context) else { return }
        guard depth < 4 else {
            appendSlashOutput(AppLocalization.string("⚠️ Too many command aliases."), context: context)
            return
        }

        let obj = result.objectValue ?? [:]
        let type = obj["type"]?.stringValue ?? ""
        let output = obj["output"]?.stringValue ?? obj["message"]?.stringValue ?? obj["notice"]?.stringValue ?? ""

        switch type {
        case "exec", "plugin":
            // Command executed server-side; show any output
            if !output.isEmpty {
                appendSlashOutput(output, context: context)
            }
        case "send", "skill":
            // These send a prompt — extract the message and send it
            let message = obj["message"]?.stringValue ?? output
            // Refused (a rewind counting this chat's turns meanwhile): the
            // rewind says so when it is done, rather than drop it silently.
            // Not the composer, which the rewind fills with the words it
            // takes back, nor a note now, which its reopen would clear.
            if !message.isEmpty, !(await sendMessage(message, attachments: [], context: context)),
               isRewindingTurns, isCurrentComposerSubmission(context) {
                slashPromptRefusedDuringRewindIn = context.durableSessionID ?? context.sessionID
            }
        case "prefill":
            let message = obj["message"]?.stringValue ?? output
            // During a rewind the composer gets the words it takes back,
            // and its reopen clears a note: told once it is done, as a
            // refused prompt is.
            if isRewindingTurns, isCurrentComposerSubmission(context) {
                if !message.isEmpty || !(obj["notice"]?.stringValue ?? "").isEmpty {
                    slashPromptRefusedDuringRewindIn = context.durableSessionID ?? context.sessionID
                }
                return
            }
            if let notice = obj["notice"]?.stringValue, !notice.isEmpty {
                appendSlashOutput(notice, context: context)
            }
            if !message.isEmpty, isCurrentComposerSubmission(context) {
                prefillComposer(message)
            }
        case "alias":
            // Re-execute with the target command
            let target = obj["target"]?.stringValue ?? obj["command"]?.stringValue ?? obj["name"]?.stringValue ?? ""
            if !target.isEmpty {
                do {
                    guard isCurrentComposerSubmission(context) else { return }
                    let nestedCommand = aliasArgument.isEmpty ? target : "\(target) \(aliasArgument)"
                    let nested = try await executeGatewaySlash(
                        client: client,
                        sessionID: sessionID,
                        command: nestedCommand,
                        context: context
                    )
                    guard isCurrentComposerSubmission(context) else {
                        // Its chat left the screen: what the target printed
                        // is saved for it, as a top-level result is.
                        if let output = Self.printedSlashOutput(nested) {
                            appendSlashOutput(output, context: context)
                        }
                        return
                    }
                    await handleSlashResult(
                        nested,
                        depth: depth + 1,
                        aliasArgument: aliasArgument,
                        client: client,
                        sessionID: sessionID,
                        context: context
                    )
                    // An alias of `/approvals <mode>` wrote the mode as the
                    // typed command does: read it back too (issue 3850).
                    let targetName = target.trimmingCharacters(in: .whitespaces)
                        .drop(while: { $0 == "/" }).split(separator: " ").first.map { $0.lowercased() }
                    if targetName == "approvals", !aliasArgument.isEmpty {
                        await readApprovalModeAfterCommand(client: client, sessionID: sessionID)
                    }
                } catch {
                    if error is CancellationError, !isCurrentComposerSubmission(context) { return }
                    appendSlashOutput(
                        AppLocalization.string("⚠️ Alias target failed: \(UserFacingError.message(for: error))"),
                        context: context
                    )
                }
            } else if !output.isEmpty {
                appendSlashOutput(output, context: context)
            }
        default:
            // Unknown type — show output if present
            if !output.isEmpty {
                appendSlashOutput(output, context: context)
            }
        }
    }

    /// Saves a note for a chat that isn't on screen, under the runtime id
    /// it ran on, or the durable id Hermes confirmed for it; never the
    /// scroll identity's canonical id, which can still name the chat open
    /// before a new one (issue 3394).
    func persistLeftChatNote(_ text: String, id: String, timestamp: String, profile: String, runtimeSessionID: String) {
        guard let key = ChatScrollIdentityNormalization.sessionID(
            confirmedDurableSessionID(forRuntime: runtimeSessionID) ?? runtimeSessionID
        ) else { return }
        persistLocalNote(LocalChatNoteRecord(id: id, profile: profile, sessionId: key, timestamp: timestamp, content: text))
    }

    /// A /btw or /background answer for a chat this phone ran it in that
    /// has left the screen: saved for that chat, so it shows when the chat
    /// opens (issue 3394). False for one the screen takes.
    func keepLeftChatSideAgentAnswer(_ event: StreamEvent) -> Bool {
        guard case .sideAgentComplete(let sessionID, let kind, let taskId, let text, let question) = event,
              let profile = sideAgentProfilesBySession[sessionID],
              !eventBelongsToActiveSession(sessionID),
              !sideAgentSessionIsTheChatBeingOpened(sessionID) else { return false }
        persistLeftChatNote(
            Self.sideAgentNote(kind: kind, taskId: taskId, text: text, question: question),
            id: "slash-\(UUID().uuidString)",
            timestamp: Self.reviewTimestampFormatter.string(from: Date()),
            profile: profile,
            runtimeSessionID: sessionID
        )
        return true
    }

    /// Whether a side agent's session is the chat on screen's, still being
    /// opened: its answer is held for that open. A reconcile that takes any
    /// session (another chat's open or send) doesn't make it this chat's.
    private func sideAgentSessionIsTheChatBeingOpened(_ sessionID: String) -> Bool {
        guard let reconciliation, reconciliation.accepts(sessionID), let activeSessionId else { return false }
        return reconciliation.reboundSessionIDs[sessionID] == activeSessionId
            // Less an alias another chat owns or carries too: a stale row
            // listing a handed-off runtime id never holds another chat's
            // late answer for this open (#3405).
            || followedSessionIDs(forChatOpenAs: activeSessionId).contains(sessionID)
    }

    func appendSlashOutput(
        _ text: String,
        context: ComposerSubmissionContext? = nil
    ) {
        // Unique: two notes can land in the same instant.
        let id = "slash-\(UUID().uuidString)"
        // To the millisecond: a note placed among Hermes' rows when the chat
        // opens again must not land before a row from the same second.
        let timestamp = Self.reviewTimestampFormatter.string(from: Date())
        if let context, !isCurrentComposerSubmission(context) {
            // The chat it was typed in left the screen while it ran: saved
            // for that chat, so it shows when the chat opens (issue 3394).
            // The runtime id it was typed under, or the durable id Hermes
            // confirmed for it; never the scroll identity's canonical id,
            // which can still name the chat open before a new one.
            // Only while the connection it ran on is still this one: after a
            // switch to another server, its ids could name another chat.
            if let sessionID = context.sessionID,
               context.clientIdentity == client.map(ObjectIdentifier.init),
               context.clientEpoch == activeClientEpoch {
                persistLeftChatNote(text, id: id, timestamp: timestamp, profile: context.profile, runtimeSessionID: sessionID)
            }
            return
        }
        // Over a saved copy whose restore failed for now, a row of the live
        // chat's own would take the copy's place: the note is saved with the
        // chat and shows once a Retry brings its rows back.
        if showsOfflineChatCopy, openChatOpenFailureCanBeRetried, let activeSessionId {
            persistLocalNote(LocalChatNoteRecord(
                id: id,
                profile: activeProfile,
                sessionId: reviewRecordSessionID(eventSessionId: activeSessionId),
                timestamp: timestamp,
                content: text
            ))
            return
        }
        // Mid-turn ordering rule: slash output must not land below the live
        // reasoning card's eventual commit.
        settleReasoningSegmentIntoTranscript()
        messages.append(ChatMessage(
            id: id,
            role: .system,
            content: text,
            rawContent: nil,
            timestamp: timestamp,
            author: nil
        ))
        cacheMessagePresentation()
        // Hermes never stores it: saved so the chat keeps it when it's
        // opened again (issue 3394).
        if let active = activeSessionId, !active.isEmpty {
            persistLocalNote(LocalChatNoteRecord(
                id: id,
                profile: activeProfile,
                sessionId: reviewRecordSessionID(eventSessionId: active),
                timestamp: timestamp,
                content: text
            ))
        }
    }

    /// `[btw "question"]` / `[bg task]` over the answer, as Desktop and the
    /// TUI label it.
    static func sideAgentNote(kind: SideAgentKind, taskId: String, text: String, question: String?) -> String {
        let header: String
        switch kind {
        case .btw: header = question.map { "[btw \"\($0)\"]" } ?? "[btw]"
        case .background: header = taskId.isEmpty ? "[bg]" : "[bg \(taskId)]"
        }
        return "\(header)\n\(text)"
    }

    static func formatSlashHelp() -> String {
        AppLocalization.string("**Slash Commands**\n\nType `/` followed by a command name.\n\n**Built-in:**\n• `/new` — Start a new conversation\n• `/model` — Open the model picker\n• `/yolo` — Toggle auto-approve mode\n• `/help` — Show this help\n\nUse the suggestions list to discover gateway commands.")
    }
}
