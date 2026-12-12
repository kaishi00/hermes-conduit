//
//  SendToHermesIntent.swift
//  Conduit
//
//  The "Send to Hermes" Shortcuts action: a shortcut hands Conduit some
//  text (a note, the weather, anything a Shortcut can read, on any
//  automation trigger) and Hermes gets it as a chat message, without
//  Conduit opening. With Wait for Answer on, the action gives Hermes's
//  reply back to the shortcut, so "Ask Hermes" from Siri speaks it.
//
//  It goes over the same gateway connection the app uses, so it needs no
//  plugin and works with any Hermes Conduit can reach. iOS gives an action
//  run in the background about half a minute, so a longer answer is left
//  in the chat and the shortcut is told so.
//
//  Shared shortcuts bind to this type's name and to its parameter names:
//  never rename them, and add new parameters only as optional.
//

import AppIntents
import Foundation

/// What a run asks for.
struct ShortcutSendRequest: Equatable {
    var text: String
    /// Keep every run in one chat with this name. Nil: a new chat each run.
    var chatName: String?
    /// The profile the chat lives in. Nil: the profile in use.
    var profile: String?
    var waitsForAnswer: Bool
    /// A chat picked by name (Siri, Spotlight's chats, the action's Chat
    /// picker). It wins over `chatName` and `profile`, and a run never makes
    /// a new chat for it.
    var chat: ShortcutPickedChat? = nil
    /// The title a new chat gets in place of "Shortcut: …" (a Pulse
    /// widget's Do it names its card).
    var newChatTitle: String? = nil
    /// The dashboard a Profile naming one of a combined group's dashboards
    /// was checked on: the run stops with `chatOnAnotherDashboard` if
    /// another opens while it waits, rather than sending under a profile
    /// of the same name there.
    var onlyOnDashboard: UUID? = nil
}

/// A chat the action was given, as the widget snapshot names it.
struct ShortcutPickedChat: Equatable {
    var dashboardID: UUID
    var reference: WidgetConversationReference
    /// The title the picker showed; nil for a pick the snapshot no longer lists.
    var title: String?
}

enum ShortcutSendOutcome: Equatable {
    /// Hermes replied before the run's time was up.
    case answered(String)
    /// Sent; Wait for Answer was off.
    case sent
    /// Hermes was still working when the time was up.
    case stillWorking
    /// Hermes asked a question or wants an approval in the chat.
    case needsInput
    /// The named chat was busy; Hermes queued the text there.
    case queued
    /// The named chat was busy; Hermes added the text to the reply running.
    case joinedRunningReply

    /// What the shortcut gets back.
    var text: String {
        switch self {
        case .answered(let reply): return reply
        case .sent: return AppLocalization.string("Sent to Hermes.")
        case .stillWorking: return AppLocalization.string("Hermes is still working on it. The answer will be in the chat in Conduit.", table: .phone)
        case .needsInput: return AppLocalization.string("Hermes needs your answer. Open the chat in Conduit.", table: .phone)
        case .queued: return AppLocalization.string("Hermes is busy in that chat, so it will read this when its current reply finishes.", table: .phone)
        case .joinedRunningReply: return AppLocalization.string("Hermes added this to the reply already running in that chat.", table: .phone)
        }
    }
}

struct ShortcutSendError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }

    static var empty: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("There's no text to send. Give Send to Hermes a message.", table: .phone))
    }

    static var outOfTime: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("Conduit ran out of time before it could send this. Nothing was sent; try again.", table: .phone))
    }

    static var notConnected: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("Conduit couldn't reach Hermes. Open Conduit and check the connection."))
    }

    /// Conduit has no signed-in dashboard to connect to in the background.
    static var signInRequired: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("Sign in to Hermes in Conduit first, then try again.", table: .phone))
    }

    /// The picked chat isn't on Hermes any more (deleted, or a bot removed).
    static var chatUnavailable: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("Conduit couldn't find that chat on Hermes, so nothing was sent. Pick another chat.", table: .phone))
    }

    /// Hermes didn't confirm the picked bot's chat either way: worth a retry.
    static var chatUnconfirmed: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("Conduit couldn't confirm that chat on Hermes, so nothing was sent. Try again.", table: .phone))
    }

    /// The picked chat is on a dashboard Conduit isn't connected to.
    static var chatOnAnotherDashboard: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("That chat is on another Hermes dashboard. Switch to it in Conduit first, then run this again.", table: .phone))
    }

    /// The Profile set is another combined dashboard's.
    static var profileOnAnotherDashboard: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("That profile is on another Hermes dashboard. Switch to it in Conduit first, then run this again.", table: .phone))
    }

    /// The chat's runtime was gone and reopening it failed too: Hermes's
    /// own error ("session not found") would mean nothing to the listener.
    static var reopenFailed: ShortcutSendError {
        ShortcutSendError(message: AppLocalization.string("Conduit couldn't reopen that chat, so nothing was sent. Open it in Conduit and try again.", table: .phone))
    }
}

/// Hermes operations a run needs. Closures, so AppState binds them to the
/// client in use and tests can script them.
struct ShortcutSendBackend {
    /// Waits for the connection; false when Hermes can't be reached in time.
    var connect: @MainActor (_ deadline: Date) async -> Bool
    /// Waits for the connection again after a step found it dropped, once
    /// that drop has been seen; `connect` when nil.
    var reconnect: (@MainActor (_ deadline: Date) async -> Bool)? = nil
    var activeProfile: @MainActor () -> String
    /// The picked chat as a chat to send to: a Bot Chat is its bot's chat
    /// now, found as its Bots row finds it.
    var pickedChat: @MainActor (_ chat: ShortcutPickedChat) async throws -> VoiceThreadTarget = { _ in
        throw ShortcutSendError.chatUnavailable
    }
    /// A new chat titled `title` in `profile`.
    var createChat: @MainActor (_ profile: String, _ title: String) async throws -> VoiceThreadTarget
    /// The runtime the chat's next turn runs on, resuming it when it isn't live.
    var resumeChat: @MainActor (_ chat: VoiceThreadTarget) async throws -> String
    /// The chat resumed from its saved history, never from the open chat's
    /// runtime: for when Hermes no longer has the runtime `resumeChat` gave.
    var reopenChat: @MainActor (_ chat: VoiceThreadTarget) async throws -> String
    var submit: @MainActor (_ chat: VoiceThreadTarget, _ runtimeID: String, _ text: String) async throws -> PromptSubmissionOutcome
    var liveSessions: @MainActor (_ profile: String) async throws -> [LiveSessionStatus]
    var latestReply: @MainActor (_ chat: VoiceThreadTarget) async -> ShortcutReply?
    /// The send after a reopen went in: clears what the failed try left.
    var retryLanded: @MainActor () -> Void = {}
    var sleep: (_ seconds: Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    var now: () -> Date = Date.init
}

/// A chat's newest reply, with what tells it apart from an earlier reply
/// worded the same ("Done." twice in a row).
struct ShortcutReply: Equatable {
    var text: String
    /// Hermes's saved row id. Nil for a reply that streamed into the open
    /// chat and hasn't been reloaded.
    var rowID: Int? = nil
    /// The message's id when it was read from the open chat.
    var openChatID: String? = nil
    /// The user's message it answers, when the read reached it.
    var prompt: String? = nil

    /// Whether this may be `earlier` read again. The text decides only when
    /// nothing else can. `sent`: what this run sent.
    func mayBe(_ earlier: ShortcutReply, sent: String? = nil) -> Bool {
        if let rowID, let earlierRow = earlier.rowID { return rowID == earlierRow }
        // Read from the saved history once and the open chat once, the ids
        // can't be compared: a reply to what this run sent, when the
        // earlier one answered something else, is a new turn's.
        if let sent, prompt == sent, let earlierPrompt = earlier.prompt, earlierPrompt != sent { return false }
        // A streamed reply saved since: the same one or a new one, by its
        // id alone it can't tell.
        if earlier.rowID == nil, rowID != nil { return text == earlier.text }
        if let openChatID, let earlierID = earlier.openChatID { return openChatID == earlierID }
        return text == earlier.text
    }
}

/// The chats runs with a Chat Name went to, so the next run with that name
/// joins the same chat.
struct ShortcutChatStore {
    static let storageKey = "conduit.shortcutChats.v1"
    static let maximumChats = 40

    private struct Entry: Codable {
        var key: String
        var chat: VoiceThreadTarget
        var usedAt: Date
    }

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func key(name: String, profile: String) -> String {
        profile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() + "\n"
            + name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func chat(named name: String, profile: String) -> VoiceThreadTarget? {
        let key = Self.key(name: name, profile: profile)
        return entries().first { $0.key == key }?.chat
    }

    func save(_ chat: VoiceThreadTarget, named name: String, profile: String, at date: Date = Date()) {
        let key = Self.key(name: name, profile: profile)
        var list = entries().filter { $0.key != key }
        list.append(Entry(key: key, chat: chat, usedAt: date))
        list.sort { $0.usedAt > $1.usedAt }
        write(Array(list.prefix(Self.maximumChats)))
    }

    func forget(named name: String, profile: String) {
        let key = Self.key(name: name, profile: profile)
        write(entries().filter { $0.key != key })
    }

    private func entries() -> [Entry] {
        guard let data = defaults.data(forKey: Self.storageKey) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    private func write(_ list: [Entry]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

/// One run of the action: find or make the chat, send, and wait for the
/// reply until `deadline` when asked to.
@MainActor
struct ShortcutSender {
    static let maximumTextLength = 20_000
    static let pollInterval = 1.5

    let backend: ShortcutSendBackend
    var chats = ShortcutChatStore()

    func send(_ request: ShortcutSendRequest, deadline: Date) async throws -> ShortcutSendOutcome {
        let drops = DropBudget()
        let text = String(request.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maximumTextLength))
        guard !text.isEmpty else { throw ShortcutSendError.empty }
        guard await backend.connect(deadline) else { throw ShortcutSendError.notConnected }
        let profile = Self.cleaned(request.profile) ?? backend.activeProfile()
        // A picked chat names itself: no name is kept for it.
        let name = request.chat == nil ? Self.cleaned(request.chatName).map { String($0.prefix(80)) } : nil

        var chat: VoiceThreadTarget
        var runtimeID: String
        var reused = false
        if let picked = request.chat {
            var target = try await overDrops(deadline, drops) { try await backend.pickedChat(picked) }
            // Never a new chat in its place: the run says the chat is gone,
            // or that Hermes couldn't be reached, which isn't the same.
            let resumed: String
            do {
                resumed = try await overDrops(deadline, drops) { try await backend.resumeChat(target) }
            } catch is CancellationError {
                throw CancellationError()
            } catch HermesError.notConnected, HermesError.connectionClosed, HermesError.timeout {
                throw ShortcutSendError.notConnected
            } catch let error as ShortcutSendError {
                // A reconnect after a drop that didn't land.
                throw error
            } catch {
                throw ShortcutSendError.chatUnavailable
            }
            guard !resumed.isEmpty else { throw ShortcutSendError.chatUnavailable }
            target.runtimeSessionID = resumed
            chat = target
            runtimeID = resumed
            reused = true
        } else if let name, var saved = chats.chat(named: name, profile: profile),
                  let resumed = try await resume(saved, deadline: deadline, drops: drops),
           !resumed.isEmpty {
            saved.runtimeSessionID = resumed
            chat = saved
            runtimeID = resumed
            reused = true
        } else {
            let title = name ?? Self.cleaned(request.newChatTitle).map { String($0.prefix(80)) } ?? Self.title(for: text)
            chat = try await overDrops(deadline, drops) { try await backend.createChat(profile, title) }
            runtimeID = chat.runtimeSessionID
        }
        if let name { chats.save(chat, named: name, profile: profile, at: backend.now()) }
        // A slow connection used up the run: nothing was sent.
        try Task.checkCancellation()
        guard backend.now() < deadline else { throw ShortcutSendError.outOfTime }

        // A reused chat already has replies: only a new one answers this run.
        var earlier: ShortcutReply?
        if reused && request.waitsForAnswer { earlier = await backend.latestReply(chat) }
        let outcome: PromptSubmissionOutcome
        do {
            outcome = try await overDrops(deadline, drops, unsent: true) { try await backend.submit(chat, runtimeID, text) }
        } catch let error where HermesClient.isSessionNotFoundError(error) {
            // Hermes no longer has that runtime, so nothing was sent, and the
            // reply read before the first try still marks what came before.
            // Right after a cold launch the open chat's id is the one from
            // before, until the chat's own resume: reopen the chat and send
            // once more.
            do {
                runtimeID = try await overDrops(deadline, drops) { try await backend.reopenChat(chat) }
            } catch is CancellationError {
                throw CancellationError()
            } catch HermesError.notConnected, HermesError.connectionClosed {
                throw ShortcutSendError.notConnected
            } catch let error as ShortcutSendError {
                throw error
            } catch {
                throw ShortcutSendError.reopenFailed
            }
            try Task.checkCancellation()
            chat.runtimeSessionID = runtimeID
            if let name { chats.save(chat, named: name, profile: profile, at: backend.now()) }
            guard backend.now() < deadline else { throw ShortcutSendError.outOfTime }
            do {
                outcome = try await overDrops(deadline, drops, unsent: true) { try await backend.submit(chat, runtimeID, text) }
            } catch let error where HermesClient.isSessionNotFoundError(error) {
                // The reopened runtime is gone too: nothing was sent.
                throw ShortcutSendError.reopenFailed
            }
            backend.retryLanded()
        }
        switch outcome {
        case .accepted: break
        case .queued: return .queued
        case .steered, .redirected: return .joinedRunningReply
        }
        guard request.waitsForAnswer else { return .sent }
        return try await waitForReply(in: chat, runtimeID: runtimeID, earlier: earlier, sent: text, deadline: deadline)
    }

    /// The saved chat's runtime, or nil when Hermes no longer has it (a new
    /// chat then takes the name). Cancellation still ends the run, and a
    /// dropped connection is waited out: it says nothing about the chat, so
    /// it never makes a second chat under the name.
    private func resume(_ chat: VoiceThreadTarget, deadline: Date, drops: DropBudget) async throws -> String? {
        do {
            return try await overDrops(deadline, drops) { try await backend.resumeChat(chat) }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error where Self.isDrop(error) {
            throw ShortcutSendError.notConnected
        } catch let error as ShortcutSendError {
            throw error
        } catch {
            return nil
        }
    }

    /// How many times a run reconnects after its connection dropped under
    /// it, across all its steps.
    static let maximumReconnects = 2

    /// The reconnects a run has used, shared by its steps.
    final class DropBudget {
        var reconnects = 0
    }

    /// The connection dropped under a step: the socket closed, or was found
    /// closed before the request went out.
    static func isDrop(_ error: Error) -> Bool {
        switch error {
        case HermesError.connectionClosed, HermesError.notConnected: return true
        default: return false
        }
    }

    /// A drop found before the request went out (`rpc`'s `notConnected`):
    /// Hermes never got it.
    static func isUnsentDrop(_ error: Error) -> Bool {
        if case HermesError.notConnected = error { return true }
        return false
    }

    /// Runs `step`, and when the connection dropped under it, waits for the
    /// reconnect and runs it again, while the run has time (issue 2473).
    /// Off screen a run often starts on a socket iOS let die while Conduit
    /// was suspended: it still looks open, so the first request finds it
    /// dead, and the reconnect that follows is the one the run goes on with.
    /// With `unsent` only a drop that kept the request from going out is
    /// tried again (a prompt Hermes may have taken is never sent twice).
    private func overDrops<T>(_ deadline: Date, _ drops: DropBudget, unsent: Bool = false,
                              _ step: () async throws -> T) async throws -> T {
        while true {
            do {
                return try await step()
            } catch let error where unsent ? Self.isUnsentDrop(error) : Self.isDrop(error) {
                // Out of time: nothing was sent, as when the wait below uses it up.
                guard backend.now() < deadline else { throw ShortcutSendError.outOfTime }
                guard drops.reconnects < Self.maximumReconnects else { throw error }
                drops.reconnects += 1
                try Task.checkCancellation()
                guard await (backend.reconnect ?? backend.connect)(deadline) else { throw ShortcutSendError.notConnected }
                // The wait may have used up the run: nothing more goes.
                try Task.checkCancellation()
                guard backend.now() < deadline else { throw ShortcutSendError.outOfTime }
            }
        }
    }

    /// Throws only when the run is cancelled.
    private func waitForReply(in chat: VoiceThreadTarget, runtimeID: String, earlier: ShortcutReply?, sent: String, deadline: Date) async throws -> ShortcutSendOutcome {
        var sawRunning = false
        var missed = 0
        while backend.now().addingTimeInterval(Self.pollInterval) < deadline {
            try await backend.sleep(Self.pollInterval)
            let rows: [LiveSessionStatus]
            do {
                rows = try await backend.liveSessions(chat.profile ?? backend.activeProfile())
            } catch is CancellationError {
                throw CancellationError()
            } catch HermesError.notConnected {
                // The connection went: the reply will be in the chat.
                return .stillWorking
            } catch {
                continue
            }
            let row = rows.first {
                chat.owns(sessionID: $0.runtimeSessionId) || chat.owns(sessionID: $0.storedSessionId)
            }
            if let row {
                missed = 0
                if row.status == "waiting" { return .needsInput }
                if row.isRunning {
                    sawRunning = true
                    continue
                }
                // Idle before the turn was ever seen running: either it
                // hasn't started yet (a resumed chat sits idle until it
                // does) or it finished between two polls. Only a reply says
                // which, so keep waiting until one comes.
                if !sawRunning {
                    if let reply = await newReply(in: chat, earlier: earlier, sent: sent) { return .answered(reply) }
                    continue
                }
            } else {
                // Absence proves nothing until the turn was seen running (a
                // new chat can be slow to list): only a reply ends the wait.
                if !sawRunning {
                    if let reply = await newReply(in: chat, earlier: earlier, sent: sent) { return .answered(reply) }
                    continue
                }
                // After it ran, absence counts only when it repeats.
                missed += 1
                if missed < 2 { continue }
            }
            if let reply = await newReply(in: chat, earlier: earlier, sent: sent) { return .answered(reply) }
            // The reply can land a moment after the turn ends.
            guard backend.now().addingTimeInterval(1) < deadline else { break }
            try await backend.sleep(1)
            if let reply = await newReply(in: chat, earlier: earlier, sent: sent) { return .answered(reply) }
            return .stillWorking
        }
        // Out of time: a reply that landed in the last moments still counts.
        if let reply = await newReply(in: chat, earlier: earlier, sent: sent) { return .answered(reply) }
        return .stillWorking
    }

    private func newReply(in chat: VoiceThreadTarget, earlier: ShortcutReply?, sent: String) async -> String? {
        guard var reply = await backend.latestReply(chat) else { return nil }
        reply.text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.text.isEmpty else { return nil }
        if var earlier {
            earlier.text = earlier.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if reply.mayBe(earlier, sent: sent) { return nil }
        }
        return reply.text
    }

    /// A new chat's title: the text's first line, shortened.
    static func title(for text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = trimmed.count > 60 ? String(trimmed.prefix(59)) + "…" : trimmed
        return AppLocalization.string("Shortcut: \(short)", table: .phone)
    }

    private static func cleaned(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Background-only: the text goes to Hermes without Conduit opening.
struct SendToHermesIntent: AppIntent {
    static let title: LocalizedStringResource = "Send to Hermes"
    static let description = IntentDescription(
        "Send text to your Hermes agent as a chat message. With Wait for Answer on, Hermes's reply comes back to the shortcut."
    )

    /// iOS 18–25 declaration; see `StartVoiceConversationIntent`. Must stay
    /// a boolean literal for the App Intents metadata processor.
    @available(iOS, deprecated: 26.0, message: "Use supportedModes on iOS 26+; retained for iOS 18–25.")
    static let openAppWhenRun: Bool = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        .background
    }

    @Parameter(
        title: "Message",
        requestValueDialog: "What should Hermes get?",
        inputConnectionBehavior: .connectToPreviousIntentResult
    )
    var message: String

    @Parameter(title: "Wait for Answer", default: true)
    var waitForAnswer: Bool

    @Parameter(title: "Chat Name")
    var chatName: String?

    /// The dashboard in use's profiles: a send goes out on it.
    @Parameter(title: "Profile", optionsProvider: ConduitLocalProfileOptions())
    var profile: ConduitProfileEntity?

    /// A chat to send to, picked from Conduit's chats. Wins over Chat Name
    /// and Profile.
    @Parameter(title: "Chat")
    var chat: ConduitChatEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Send \(\.$message) to Hermes") {
            \.$waitForAnswer
            \.$chat
            \.$chatName
            \.$profile
        }
    }

    init() {}

    /// iOS lets an action run in the background for about 30 seconds.
    static let runTime: TimeInterval = 25

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let picked = chat.map { ShortcutPickedChat(dashboardID: $0.workspace.dashboardID, reference: $0.reference, title: $0.title) }
        // A picked chat wins over Profile, so Profile isn't checked then.
        var onScreen: (profile: String?, dashboardID: UUID?) = (nil, nil)
        if picked == nil { onScreen = try await Self.profileOnScreen(profile?.id) }
        var request = ShortcutSendRequest(text: message, chatName: chatName, profile: onScreen.profile,
                                          waitsForAnswer: waitForAnswer, chat: picked)
        request.onlyOnDashboard = onScreen.dashboardID
        let deadline = Date().addingTimeInterval(Self.runTime)
        let text = try await Self.run(request, deadline: deadline).text
        return .result(value: text, dialog: "\(Self.spoken(text))")
    }

    /// The profile a send names, on the dashboard in use. Another combined
    /// dashboard's (Siri's list holds them too) is refused as a chat there
    /// is, since a send goes out on the dashboard in use. Releases any
    /// pending launch dashboard choice before inspecting `activeDashboardID`.
    @MainActor
    static func profileOnScreen(
        _ id: String?,
        appState: AppState? = nil,
        reason: String = "a shortcut"
    ) throws -> (profile: String?, dashboardID: UUID?) {
        let appState = appState ?? AppStateRuntimeRegistry.shared.appState
        appState.releaseLaunchDashboardChoice(for: reason)
        guard let id else { return (nil, nil) }
        let parts = ConduitProfileEntity.parts(of: id)
        guard let dashboardID = parts.dashboardID else { return (id, nil) }
        guard appState.activeDashboardID == dashboardID else {
            throw ShortcutSendError.profileOnAnotherDashboard
        }
        return (parts.profile, dashboardID)
    }

    /// What Siri says: a long answer is cut, the shortcut still gets it whole.
    static func spoken(_ text: String) -> String {
        text.count > 600 ? String(text.prefix(599)) + "…" : text
    }

    @MainActor
    private static func run(_ request: ShortcutSendRequest, deadline: Date) async throws -> ShortcutSendOutcome {
        try await AppStateRuntimeRegistry.shared.appState.sendFromShortcut(request, deadline: deadline)
    }
}
