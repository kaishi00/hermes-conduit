//
//  ComposerBar.swift
//  Conduit
//
//  Composer controls are derived from AppState.turnState. A reconnecting or
//  synchronizing session is intentionally non-interactive until Hermes returns
//  an authoritative `running` value.
//

import AVFoundation
import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// Mounts the composer behind `.equatable()`, equal by AppState identity:
/// the composer's StateObject would otherwise make every ChatView redraw
/// rebuild it. The composer redraws on its own for what it shows
/// (ComposerUpdates), its state and its environment. The gate is its own
/// small type with a synthesized `==`, so a new member of the composer
/// doesn't recompile the app (Conduit/Services/EquatableWrappers.swift).
struct ComposerBarGate: View, Equatable {
    @IdentityEquatable var appState: AppState

    var body: some View {
        ComposerBar(appState: appState)
    }
}

/// What the composer's glass container holds, as one named type. The
/// container's generic `Content` is this struct, not the composer's long
/// modifier chain, so resolving the container's type metadata stops at a
/// single nominal type (issue 4539). Before iOS 26 it shows with no
/// container, and the branch's type is as short. The body is
/// `composerContent` unchanged;
/// `bar` is a copy of the composer as it was just updated: SwiftUI writes its
/// state, seeds and environment values in before each body run, so the copy
/// changes whenever the composer does, and its reads are the same ones.
private struct ComposerGlassContent: View {
    let bar: ComposerBar

    var body: some View {
        bar.composerContent
    }
}

/// The chat's composer, mounted through ComposerBarGate.
struct ComposerBar: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// Redraws only when something the composer shows changes, not on
    /// every AppState publish (ComposerUpdates.swift).
    @StateObject private var updates: ComposerUpdates
    private var appState: AppState { updates.appState }
    /// The chat it writes to (ComposerChat.swift): the chat on screen.
    private var chat: any ComposerChat { updates.chat }
    /// The chat on screen's composer, with everything; one beside it
    /// leaves out what it doesn't have yet: the model picker (its model
    /// only reads), the context breakdown (its ring only reads), delegate
    /// agents, voice and a takeover (stage 3).
    private var writesToChatOnScreen: Bool { chat === appState }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The text view's own size, which a wide column grows
    /// (`ComposerPasteTextView.bodyFont`).
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.columnText) private var columnText
    @Environment(\.chatTextSize) private var chatTextSize
    /// A chat window's voice button opens the main window when it's closed.
    @Environment(\.openWindow) private var openWindow
    @State private var text = ""
    @State private var composerTextHeight = ComposerPasteTextView.minimumHeight
    @State private var attachments: [Attachment] = []
    /// A whole reply attached with its Quote button (#385); it rides along
    /// with the next message.
    @State private var replyReference: ComposerReplyReference?
    /// The quote whose comment sheet is open (desktop issue 1672).
    @State private var editingQuote: ComposerQuoteEditTarget?
    /// This composer, to the quote marks it publishes in the transcript.
    @State private var quoteMarksOwner = UUID()
    @State private var showAttachmentMenu = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showDocumentPicker = false
    @State private var showCamera = false
    @State private var isFocused = false
    @State private var isShowingSlashSuggestions = false
    /// The suggestion row a hardware keyboard's arrows highlighted, in the
    /// list that shows (slash commands, else mentions). Typing clears it.
    @State private var suggestionHighlight: Int?
    /// The draft whose mention list Escape closed; it stays closed until
    /// the draft changes.
    @State private var mentionsDismissedFor: String?
    @State private var composerErrorMessage: String?
    /// NOT view state: the store is owned by AppState because it must
    /// outlive this view's unmount (the room surface swap destroys the
    /// subtree — a `@State` store here would die with the draft it holds).
    private var draftStore: ComposerDraftStore { appState.composerDraftStore }
    @State private var editorIdentity = UUID()
    /// Generation of intentional composer text replacements. Every program
    /// path that replaces the composer content routes through
    /// `replaceComposerText(_:)` and advances this, so the UIKit editor
    /// bridge applies the change exactly once — and, crucially, so ordinary
    /// SwiftUI invalidations (streaming, reasoning, busy state) arrive with
    /// an UNCHANGED revision and can never rewrite the editor or move the
    /// cursor mid-typing.
    @State private var composerRevision: UInt64 = 0
    /// The latest replacement puts the cursor after the text.
    @State private var composerCursorAtEnd = false
    @State private var loadedDraftKey: ComposerDraftKey?
    /// The draft as the field loaded it: an untouched field never overwrites
    /// a newer copy the host applied (or puts back a cleared one).
    @State private var loadedDraftContent: ComposerDraft?
    @State private var collapsedSubmission = CollapsedSubmission()
    /// The stored id of the chat the field's words were loaded for: saved
    /// with them, though Hermes hands their key's runtime id on while the
    /// field stays mounted (#2794 review).
    @State private var loadedDraftOwner: String?
    /// The store's clear count when the draft was loaded: a sign-out or a
    /// server switch since then cleared the store on purpose.
    @State private var loadedDraftClearCount: UInt64 = 0
    @State private var photoImportContext: AsyncAttachmentContext?
    @State private var photoImportGeneration: UInt64 = 0
    @State private var documentImportContext: AsyncAttachmentContext?
    @State private var cameraImportContext: AsyncAttachmentContext?
    @State private var attachmentGeneration: UInt64 = 0
    /// Drops still staging their files, by where each began: Send waits
    /// for the ones of the draft on screen (issue 3637).
    @State private var stagingDropOrigins: [AsyncAttachmentContext] = []
    @State private var suppressNextTextChangeSuggestions = false
    /// Round 6: non-nil presents the Repair Connection wizard seeded from
    /// the failed connection.
    @State private var repairContext: ConnectionRepairContext?
    /// Local, device-only input preference. Until it is set, Return sends
    /// on a Mac and inserts a newline on iPhone and iPad
    /// (`ComposerReturnKey.sendsByDefault`).
    @AppStorage(ComposerReturnKey.preferenceKey) private var returnKeySends = ComposerReturnKey.sendsByDefault
    @AppStorage(AttachmentSizeLimit.preferenceKey) private var attachmentLimitMegabytes = AttachmentSizeLimit.defaultMegabytes
    /// The app's choice for the big button beside the chat (V2); the
    /// profile's own, if any, is in `updates.inputs`.
    @AppStorage(ChatVoiceButtonAction.key) private var appChatVoiceButton = ChatVoiceButtonAction.defaultValue.rawValue
    /// A voice message recorded from the composer's mic.
    @ObservedObject private var voiceMessages = VoiceMessageRecorder.shared
    /// Whether the composer rested when a press on the voice message mic
    /// began: it keeps that layout until the press ends, and through a
    /// recording the press locked, so the mic stays under the finger and
    /// stays the locked recording's Send (issue 4082).
    @State private var voiceMessagePressRests: Bool?
    @Namespace private var glassNamespace
    /// The dictate button types into the draft (#290, #335).
    @StateObject private var dictation = ComposerDictationService()
    /// Hermes dictations whose words never came, kept for Retry.
    @ObservedObject private var dictationClips = DictationClipInbox.shared
    /// The draft as it was when dictation began; dictated text goes after it.
    @State private var dictationPrefix = ""
    /// The draft as dictation last wrote it, so the full editor, which
    /// reports every change the same way, can tell it from typing.
    @State private var dictatedDraft: String?
    /// The whole draft as dictation last wrote it, typed words around it
    /// included, read against the sent message for the corrections the
    /// person made (issue 4858). An emptied draft forgets it.
    @State private var draftAsDictated: String?
    /// Corrections the last sent message made to its dictation, offered to
    /// remember; nothing is kept without the person's yes.
    @State private var correctionOffer: [DictationCorrection] = []
    /// The full-screen editor for long drafts (#335).
    @State private var isShowingFullEditor = false
    /// A send or Stop from the full editor kept focus: the field takes it
    /// once the sheet has gone.
    @State private var focusesAfterFullEditor = false
    /// V2's conversation: rest as a slim bar until the composer is used.
    @Environment(\.v2ComposerRests) private var restsWhenIdle
    /// A hidden tab's chat, or one split Settings covers, keeps its field
    /// (and its focus): Return and ⌘Return don't send from it.
    @Environment(\.v2Shell) private var shell
    /// A Mac, or an iPad with the room: V2's composer keeps its controls
    /// showing, the big voice button beside it (#1483).
    @Environment(\.composerStaysExpanded) private var staysExpanded
    /// Kept expanded a moment after use ends, so a tap on a control (which
    /// can take focus from the field) doesn't collapse it under the finger.
    @State private var holdsExpanded = false
    @State private var collapseTask: Task<Void, Never>?
    /// A resync has kept the composer off past `ResyncGrace.duration`:
    /// dictate and Attach dim.
    @State private var resyncOutlastedGrace = false
    /// The action, placeholder and chat as last shown outside a resync:
    /// through a short one (`resyncHoldsLook`) Send and the placeholder keep
    /// them rather than blink.
    @State private var settledLook: ComposerSettledLook?

    /// AppState lives as long as the app (ConduitApp), so the StateObject
    /// made for the first one is the one every later init names.
    /// `chat` is the chat it writes to: nil for the chat on screen, or a
    /// kept chat's (`KeptComposerChat`) beside it.
    init(appState: AppState, chat: (any ComposerChat)? = nil) {
        _updates = StateObject(wrappedValue: ComposerUpdates(appState, chat: chat))
    }

    struct AsyncAttachmentContext: Equatable {
        let editorIdentity: UUID
        let draftKey: ComposerDraftKey
        let attachmentGeneration: UInt64
    }

    /// About three lines of body text: below this a draft is short enough
    /// to read in place, so the expand icon stays out of the way.
    static let fullEditorThreshold: CGFloat = 80

    static func showsFullEditorButton(measuredHeight: CGFloat, restingHeight: CGFloat = ComposerPasteTextView.minimumHeight) -> Bool {
        // At large Text Sizes, or in a wide column that grows its text, one
        // line alone can reach 80 pt; the icon still waits for more than a
        // line.
        measuredHeight >= max(fullEditorThreshold, restingHeight + 20)
    }

    /// The text field's height: what it measured, never under one line of
    /// its own font. The state starts at the system's line, and a wide Mac
    /// column's is taller, so its first frame doesn't jump once it measures.
    /// An empty draft is one line whatever was measured last: a height the
    /// field reported for earlier words (another chat's, a sent draft's)
    /// can land after the reset, and left a fresh New Chat's composer tall
    /// with the expand icon beside its placeholder (build 284).
    static func textFrameHeight(measured: CGFloat, resting: CGFloat, draftIsEmpty: Bool) -> CGFloat {
        draftIsEmpty ? resting : max(measured, resting)
    }

    /// One line of the text view's own font: what the composer goes back
    /// to after a send.
    private var restingTextHeight: CGFloat {
        ComposerPasteTextView.minimumHeight(for: ComposerPasteTextView.bodyFont(in: sizeCategory, from: columnText, chatSize: chatTextSize.size))
    }

    static func composerDraftKey(for sessionID: String?, profile: String, dashboard: UUID?) -> ComposerDraftKey {
        ComposerDraftKey(
            dashboard: dashboard,
            profile: profile,
            sessionID: sessionID ?? ComposerDraftKey.newConversationSessionID
        )
    }

    /// The draft a composer that's leaving it (going away, or handing off
    /// to another chat) keeps: the one in the field, unless the store was
    /// cleared since it was loaded.
    static func draftKeyToKeep(
        loaded: ComposerDraftKey?,
        loadedClearCount: UInt64,
        storeClearCount: UInt64
    ) -> ComposerDraftKey? {
        guard loadedClearCount == storeClearCount else { return nil }
        return loaded
    }

    /// A prefill goes in only over the draft it was made for, or the same
    /// chat under its other id.
    static func shouldApplyPrefill(
        for target: ComposerDraftKey?,
        loaded: ComposerDraftKey?,
        identity: ChatScrollSessionIdentity
    ) -> Bool {
        guard let target, let loaded else { return false }
        return draftKeysAreEquivalent(target, loaded, identity: identity)
    }

    /// Whether the composer showing `draftDashboard`'s draft takes this
    /// restore now: its own dashboard's, or another's refused words (kept
    /// only in memory, so they go to their chat's stored draft). One kept
    /// in a file (a waiting message, a share, a dictation retry) waits for
    /// its own dashboard's composer.
    static func handlesRestoreRequest(_ request: ComposerRestoreRequest, draftDashboard: UUID?, activeDashboard: UUID?) -> Bool {
        if request.dashboardID == draftDashboard { return true }
        let livesInMemory = request.pending == nil && request.sharedDraftID == nil && request.dictationClipID == nil
        // The dashboard on screen's while a far chat's draft is loaded: its
        // file waits for its own composer too.
        if request.dashboardID == activeDashboard { return livesInMemory }
        return request.dashboardID == request.key.dashboard && livesInMemory
    }

    static func draftKeysAreEquivalent(
        _ lhs: ComposerDraftKey,
        _ rhs: ComposerDraftKey,
        identity: ChatScrollSessionIdentity
    ) -> Bool {
        guard lhs.dashboard == rhs.dashboard, lhs.profile == rhs.profile else { return false }
        if lhs == rhs { return true }
        guard !lhs.isNewConversation, !rhs.isNewConversation else { return false }
        return identity.areEquivalent(lhs.sessionID, rhs.sessionID)
    }

    /// `sameChat`: the chat's draft under another id still takes it (a
    /// read back can bind the chat a new runtime id while a file stages;
    /// the field stays then, `handoffComposer`).
    static func shouldAcceptAsyncAttachmentCompletion(
        startedIn origin: AsyncAttachmentContext,
        currentEditorIdentity: UUID,
        currentDraftKey: ComposerDraftKey,
        currentAttachmentGeneration: UInt64,
        sameChat: (ComposerDraftKey, ComposerDraftKey) -> Bool = (==)
    ) -> Bool {
        origin.editorIdentity == currentEditorIdentity
            && sameChat(origin.draftKey, currentDraftKey)
            && origin.attachmentGeneration == currentAttachmentGeneration
    }

    static func photoImportContext(
        editorIdentity: UUID,
        draftKey: ComposerDraftKey,
        attachmentGeneration: UInt64
    ) -> AsyncAttachmentContext {
        AsyncAttachmentContext(
            editorIdentity: editorIdentity,
            draftKey: draftKey,
            attachmentGeneration: attachmentGeneration
        )
    }

    static func shouldAcceptPhotoPickerCompletion(
        openedIn origin: AsyncAttachmentContext?,
        currentEditorIdentity: UUID,
        currentDraftKey: ComposerDraftKey,
        currentAttachmentGeneration: UInt64,
        sameChat: (ComposerDraftKey, ComposerDraftKey) -> Bool = (==)
    ) -> Bool {
        guard let origin else { return false }
        return shouldAcceptAsyncAttachmentCompletion(
            startedIn: origin,
            currentEditorIdentity: currentEditorIdentity,
            currentDraftKey: currentDraftKey,
            currentAttachmentGeneration: currentAttachmentGeneration,
            sameChat: sameChat
        )
    }

    static func shouldClearPhotoImportContext(
        completingGeneration: UInt64,
        completingContext: AsyncAttachmentContext,
        currentGeneration: UInt64,
        currentContext: AsyncAttachmentContext?
    ) -> Bool {
        completingGeneration == currentGeneration && completingContext == currentContext
    }

    static func shouldShowSlashSuggestions(
        for text: String,
        isProgrammaticDraftRestore: Bool
    ) -> Bool {
        guard !isProgrammaticDraftRestore else { return false }
        return slashPrefix(in: text) != nil || slashArgumentQuery(in: text) != nil
    }

    /// Whether a draft reads as a slash command: a `/` first, leading
    /// spaces and newlines aside. The chat's suggestions and the room's
    /// note (issue 3669) both read it this way; the chat's own command
    /// read (`slashPrefix`) is stricter on top, since it takes one word.
    static func readsAsSlashCommand(_ text: String) -> Bool {
        text.drop(while: \.isWhitespace).hasPrefix("/")
    }

    private static func slashPrefix(in text: String) -> String? {
        guard readsAsSlashCommand(text) else { return nil }
        let trimmed = text.replacingOccurrences(of: "^\\s+", with: "", options: .regularExpression)
        let prefix = String(trimmed.dropFirst())
        guard !prefix.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        return prefix.lowercased()
    }

    /// `/fast ul` → ("fast", "ul"): the command typed and the first word of
    /// its argument so far, while that word is the last thing typed. Hermes'
    /// subcommands for the command complete it.
    static func slashArgumentQuery(in text: String) -> (command: String, partial: String)? {
        let trimmed = text.replacingOccurrences(of: "^\\s+", with: "", options: .regularExpression)
        guard trimmed.hasPrefix("/"), !trimmed.contains(where: \.isNewline) else { return nil }
        let body = trimmed.drop(while: { $0 == "/" })
        guard let space = body.firstIndex(of: " ") else { return nil }
        let command = body[..<space]
        let partial = body[space...].drop(while: { $0 == " " })
        guard !command.isEmpty, !partial.contains(" ") else { return nil }
        return (command.lowercased(), partial.lowercased())
    }

    /// Hermes' subcommands for the command being typed that start with what
    /// is typed so far, as suggestion rows whose name is `command sub`.
    static func slashArgumentSuggestions(
        for text: String,
        commands: [SlashCommand],
        subcommands: [String: [String]]
    ) -> [SlashCommand] {
        guard let query = slashArgumentQuery(in: text),
              let command = commands.first(where: { $0.name == query.command || $0.aliases.contains(query.command) }),
              let subs = subcommands[command.name] else { return [] }
        return subs
            .filter { $0.lowercased().hasPrefix(query.partial) && $0.lowercased() != query.partial }
            .map { SlashCommand(name: "\(query.command) \($0)", description: "") }
    }

    static func pastedImageAttachmentMetadata(for typeIdentifier: String) -> (name: String, mimeType: String) {
        guard let type = UTType(typeIdentifier),
              type.conforms(to: .image),
              let mimeType = type.preferredMIMEType,
              let filenameExtension = type.preferredFilenameExtension,
              !mimeType.contains("/*") else {
            return ("pasted-image.png", "image/png")
        }
        return ("pasted-image.\(filenameExtension)", mimeType)
    }

    static func pastedImageErrorMessage(_ message: String) -> String {
        AppLocalization.string("Could not paste image: \(message)", table: .chat)
    }

    private var hasText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasQuoteComment
    }

    /// A comment on a quote is words to send, with nothing typed under the
    /// quotes (desktop issue 1672).
    private var hasQuoteComment: Bool {
        replyReference?.quotes.contains(where: \.hasComment) ?? false
    }

    /// The only sanctioned way to replace composer content programmatically.
    /// Advances the editor's programmatic revision alongside the text so the
    /// change is applied to the UIKit editor exactly once, and so the bridge
    /// can keep these replacements from ever surfacing as user input — the
    /// user-edit ownership signal lives in that bridge's
    /// `textViewDidChange`, guarded by the same machinery.
    private func replaceComposerText(_ newValue: String, cursorAtEnd: Bool = false) {
        text = newValue
        composerCursorAtEnd = cursorAtEnd
        composerRevision &+= 1
    }

    /// Adds `@tag ` to the draft from the + menu and puts the cursor after it.
    private func mention(_ candidate: MentionAutocomplete.Candidate) {
        Haptics.selection()
        replaceComposerText(MentionAutocomplete.inserting(text, with: candidate), cursorAtEnd: true)
        Task { @MainActor in
            isFocused = true
        }
    }

    /// "New Chat" beside the screenshot: what was typed goes with it, so
    /// none of it is left behind in this chat's draft.
    private func moveScreenshotToNewChat() {
        let carried = text
        replaceComposerText("")
        Task { await appState.moveComposerScreenshotToNewChat(carrying: carried) }
    }

    /// Returns the slash prefix being typed, or nil if the cursor has moved
    /// beyond the command name. Leading whitespace is accepted on purpose.
    private var slashPrefix: String? {
        Self.slashPrefix(in: text)
    }

    private var filteredSlashCommands: [SlashCommand] {
        guard let prefix = slashPrefix else {
            return Self.slashArgumentSuggestions(
                for: text,
                commands: chat.slashCommands,
                subcommands: chat.slashSubcommands
            )
        }
        if prefix.isEmpty {
            return chat.slashCommands
        }
        return chat.slashCommands.filter { cmd in
            cmd.name.lowercased().hasPrefix(prefix) ||
            cmd.aliases.contains(where: { $0.lowercased().hasPrefix(prefix) })
        }
    }

    private var showsSlashSuggestionList: Bool {
        isShowingSlashSuggestions && !filteredSlashCommands.isEmpty
    }

    // A pick, by click, tap or key, puts the cursor after what it put in,
    // so the next word follows it instead of landing inside it (issue 2048).
    private func pickSlashSuggestion(_ command: SlashCommand) {
        replaceComposerText("/\(command.name) ", cursorAtEnd: true)
        isShowingSlashSuggestions = false
    }

    private func pickMentionSuggestion(_ candidate: MentionAutocomplete.Candidate) {
        replaceComposerText(MentionAutocomplete.completing(text, with: candidate), cursorAtEnd: true)
    }

    /// What the field's arrows, Tab, Escape and a highlighted Return act
    /// on, while a list shows (ComposerSuggestionKeys).
    private var suggestionKeys: ComposerSuggestionKeys? {
        let count = showsSlashSuggestionList ? filteredSlashCommands.count : mentionCandidates.count
        guard count > 0 else { return nil }
        return ComposerSuggestionKeys(hasHighlight: (suggestionHighlight ?? count) < count) { key in
            handleSuggestionKey(key)
        }
    }

    private func handleSuggestionKey(_ key: ComposerSuggestionKey) {
        let slash = showsSlashSuggestionList ? filteredSlashCommands : []
        let mentions = slash.isEmpty ? mentionCandidates : []
        let count = slash.isEmpty ? mentions.count : slash.count
        switch key {
        case .up, .down:
            suggestionHighlight = ComposerSuggestionHighlight.moved(suggestionHighlight, by: key, count: count)
        case .dismiss:
            suggestionHighlight = nil
            if !slash.isEmpty {
                isShowingSlashSuggestions = false
            } else {
                mentionsDismissedFor = text
            }
        case .choose, .chooseFirst:
            guard let index = ComposerSuggestionHighlight.picked(suggestionHighlight, by: key, count: count) else { return }
            suggestionHighlight = nil
            Haptics.selection()
            if !slash.isEmpty {
                pickSlashSuggestion(slash[index])
            } else {
                pickMentionSuggestion(mentions[index])
            }
        }
    }

    /// Roster bots matching a trailing `@query`, while the field has focus and takes text.
    private var mentionCandidates: [MentionAutocomplete.Candidate] {
        guard isTyping, mentionsDismissedFor != text,
              let query = MentionAutocomplete.activeQuery(in: text) else { return [] }
        return MentionAutocomplete.filter(chat.composerMentionCandidates, query: query)
    }

    private var action: ComposerAction {
        // A slash command runs on Hermes, so it waits for the chat itself
        // rather than being sent later.
        if chat.composerWaitsForChat, Self.slashPrefix(in: text) != nil { return .unavailable }
        // A waiting screenshot rides on the next new turn only, so while
        // Hermes replies it doesn't turn the typed message into a Queue.
        let screenshotCounts = pendingScreenshot != nil && !chat.turnState.isRunning
        return chat.composerAction(hasText: hasText, hasAttachments: !attachments.isEmpty || screenshotCounts)
    }

    /// A screenshot from Ask Hermes About Screen waiting on this chat. It
    /// is AppState's, not the draft's, so a spoken question can carry it.
    private var pendingScreenshot: Attachment? {
        guard writesToChatOnScreen else { return nil }
        return appState.pendingScreenshot(forSession: chat.activeSessionId)
    }

    /// The chat the composer types into: a saved copy's or a New Chat's
    /// while one is on screen (AppState+PendingSend.swift).
    private var activeDraftKey: ComposerDraftKey {
        chat.composerDraftKeyOnScreen
    }

    private var stopOnly: Bool {
        action == .stop
    }

    private var looksStopOnly: Bool {
        lookAction == .stop
    }

    /// Return and ⌘Return send only from the chat on screen: not a hidden
    /// tab's, one split Settings covers, or one a Bot Chat on its way covers.
    private var returnKeysReachChat: Bool {
        shell.chatTakesKeys && !updates.inputs.botChatComing
    }

    private var actionSymbol: String {
        switch lookAction {
        case .stop: return "stop.fill"
        case .steer: return BusyInputMode.steer.symbol
        case .interrupt: return BusyInputMode.interrupt.symbol
        case .queue: return BusyInputMode.queue.symbol
        case .send: return "arrow.up"
        case .unavailable: return showsEmptyDraftSend ? "arrow.up" : "lock"
        }
    }

    /// Beside the big voice button, an empty draft in a chat that takes
    /// messages (not an offline copy or a chat still being made) shows Send dimmed, not the lock of a composer that can't
    /// send at all.
    private var showsEmptyDraftSend: Bool {
        Self.showsEmptyDraftSend(
            action: lookAction,
            voiceButtonBeside: keepsVoiceButtonBeside,
            composerIsEnabled: chat.composerIsEnabled || heldLook != nil
        )
    }

    static func showsEmptyDraftSend(action: ComposerAction, voiceButtonBeside: Bool, composerIsEnabled: Bool) -> Bool {
        voiceButtonBeside && action == .unavailable && composerIsEnabled
    }

    private var actionTitle: String? {
        nil
    }

    private var actionTint: Color {
        switch lookAction {
        case .stop: return .red
        case .steer, .queue: return .conduitAura
        case .interrupt: return .orange
        case .send: return .conduitAccent
        case .unavailable: return .secondary.opacity(0.48)
        }
    }

    private var actionSurfaceTint: Color {
        lookAction == .unavailable ? Color.primary.opacity(0.025) : actionTint
    }

    /// Solid, so the chat scrolling under the composer never shows
    /// through what is being typed.
    private var composerFoundation: Color {
        colorScheme == .dark
            ? Color(red: 0.072, green: 0.080, blue: 0.106)
            : Color.white
    }

    private var composerStroke: Color {
        return colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09)
    }

    /// The composer with its padding and the handlers for requests from
    /// AppState and the draft. The chain is cut into stages, each one's
    /// input type erased, so no one view type here is long: iOS 27 decodes a
    /// view's type on the main thread's stack as it first draws, and the
    /// composer's, spelled out whole, ran it past its end as a chat opened
    /// (issue 4539; 18 TestFlight logs of builds 301 to 306). Erased rather
    /// than wrapped in named views: those would each hold a copy of this
    /// struct, and its copies on the stack cost what the cut saves.
    private var composerWithRequestHandlers: some View {
        let content = Group {
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 16) {
                    ComposerGlassContent(bar: self)
                }
            } else {
                ComposerGlassContent(bar: self)
            }
        }
        return voiceStage(AnyView(requestStage(AnyView(layoutStage(AnyView(content))))))
    }

    private func layoutStage(_ content: AnyView) -> some View {
        content
        // The voice button beside the resting bar centres on it.
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: V2RestingComposerHeightKey.self, value: rests ? proxy.size.height : 0)
            }
        }
        // Resting, or staying expanded, the voice button keeps its spot on
        // the trailing side.
        .padding(.leading, rests || keepsVoiceButtonBeside ? 16 : (restsWhenIdle ? 12 : 14))
        .padding(.trailing, Self.trailingInset(
            keepsButtonSpot: rests || keepsVoiceButtonBeside,
            roundButtonBeside: roundButtonBeside,
            restsWhenIdle: restsWhenIdle
        ))
        .padding(.top, 8)
        .padding(.bottom, 10)
        .animation(restsWhenIdle ? ConduitMotion.ease(reduceMotion: reduceMotion) : nil, value: inUseOrHeld)
        .preference(key: V2ComposerExpandedKey.self, value: restsWhenIdle && !keepsVoiceButtonBeside && !rests)
        .preference(key: V2ComposerTypingKey.self, value: typesInPlace)
        .preference(key: V2ComposerDraftKey.self, value: .init(holds: hasText, typing: typesInPlace))
        .onChange(of: composerInUse, initial: true) { _, inUse in
            guard restsWhenIdle else { return }
            composerUseChanged(inUse)
        }
        // One photo picker for both attach buttons (resting and expanded),
        // so it survives the composer expanding under it.
        .photosPicker(
            isPresented: $showAttachmentMenu,
            selection: $photoItems,
            maxSelectionCount: Self.photoPickerSelectionLimit,
            selectionBehavior: .ordered,
            matching: .any(of: [.images, .videos])
        )
        .conduitOutOfProcessAccentTint()
    }

    private func requestStage(_ content: AnyView) -> some View {
        content
        // A card's send and tap buttons wait while something is staged, since
        // the message they send would take it along.
        .onChange(of: attachments.isEmpty && pendingScreenshot == nil, initial: true) { _, nothingStaged in
            chat.predictive.stagedAttachmentsChanged(!nothingStaged)
        }
        .onChange(of: text) { _, newValue in
            let isProgrammaticDraftRestore = suppressNextTextChangeSuggestions
            suppressNextTextChangeSuggestions = false
            suggestionHighlight = nil
            if mentionsDismissedFor != newValue { mentionsDismissedFor = nil }
            composerErrorMessage = nil
            if newValue.isEmpty {
                draftAsDictated = nil
                composerTextHeight = restingTextHeight
            }
            // Show suggestions when actively typing a slash command prefix
            withAnimation(ConduitMotion.response) {
                isShowingSlashSuggestions = Self.shouldShowSlashSuggestions(
                    for: newValue,
                    isProgrammaticDraftRestore: isProgrammaticDraftRestore
                )
            }
            // The suggestion row folds while typing and asks once it pauses.
            chat.predictiveDraftChanged(newValue)
        }
        .onChange(of: updates.inputs.prefillToken) { _, _ in
            applyPendingPrefill()
        }
        .onChange(of: updates.inputs.quoteRequest) { _, request in
            applyQuoteRequest(request)
        }
        .onChange(of: updates.inputs.dropRequest) { _, request in
            guard let request, chat.consumeComposerDropRequest(request.id) else { return }
            handleDroppedFiles(request.providers)
        }
        .onChange(of: updates.inputs.predictiveRequest) { _, request in
            applyPredictiveRequest(request)
        }
        .onChange(of: updates.inputs.focusRequest) { _, request in
            applyFocusRequest(request)
        }
        .onChange(of: updates.inputs.activeSessionId) { _, sessionID in
            // Another chat: an unsent voice message for the last one is
            // dropped (kept for it if a send had started, leaveChat); one
            // whose Send was tapped still goes to its own chat
            // (sendRecordedVoiceMessage). Only the on-screen composer
            // records, so only it lets go.
            if writesToChatOnScreen, voiceMessages.isActive, !voiceMessages.isSending, !voiceMessages.isSendRequested,
               voiceMessages.sessionID != sessionID {
                voiceMessages.leaveChat()
            }
        }
    }

    private func voiceStage(_ content: AnyView) -> some View {
        content
        // A locked recording sent, cancelled or ended lets go of the
        // layout its press held.
        .onChange(of: voiceMessages.isLocked) { _, locked in
            if !locked, !voiceMessages.isHeld { voiceMessagePressRests = nil }
        }
        // And any recording's end does, whatever became of the press.
        .onChange(of: voiceMessages.isActive) { _, active in
            if !active { voiceMessagePressRests = nil }
        }
        .onChange(of: voiceMessages.errorMessage) { _, message in
            // A recording that couldn't start or save has no bar to show
            // its reason in; the composer's own error line does.
            guard let message, !voiceMessages.isActive else { return }
            appState.errorMessage = message
            voiceMessages.errorMessage = nil
        }
        .onChange(of: photoItems) { _, _ in
            handlePhotoSelection()
        }
        .onChange(of: updates.inputs.chatTakeover?.readyToken) { _, _ in
            resendAfterChatTakeover()
        }
        .onChange(of: loadedDraftKey) { _, _ in
            // Back in a chat that was taken over while another was open:
            // its draft is loaded now, so send it.
            resendAfterChatTakeover()
        }
        .onReceive(NotificationCenter.default.publisher(for: .composerDraftStoreRemoteChange)) { notification in
            remoteDraftStoreChanged(notification)
        }
        .onChange(of: action) { _, _ in
            // The composer offers Send again (a turn finished, or sync
            // settled after the refusal).
            resendAfterChatTakeover()
        }
    }

    var body: some View {
        let _ = TranscriptPerf.note(.composerBarBody)
        readsStage(AnyView(sessionStage(AnyView(lifecycleStage(AnyView(composerWithRequestHandlers))))))
    }

    private func lifecycleStage(_ content: AnyView) -> some View {
        content
        .onAppear {
            if loadedDraftKey == nil {
                loadDraft(for: activeDraftKey)
            }
            applyComposerRestoreRequests()
            applyPendingPrefill()
            // A screenshot chat can open before this composer is on screen.
            applyFocusRequest(chat.composerFocusRequest)
            focusOnOpen()
        }
        .onReceive(ComposerPaste.requests) { target in
            // ⌘V in the open chat's transcript is that chat's composer's.
            guard writesToChatOnScreen else { return }
            pasteFromTranscript(target)
        }
        .onChange(of: updates.inputs.draftKeyOnScreen) { oldKey, newKey in
            handoffComposer(to: newKey)
            // Words kept on their way back while another dashboard was on
            // screen land once theirs is back (issue 2702).
            if oldKey.dashboard != newKey.dashboard { applyComposerRestoreRequests() }
        }
        .onChange(of: updates.inputs.hasRoomSurface) { _, roomActive in
            // The room surface unmounts this composer's subtree. Persist the
            // typed draft BEFORE it goes, so returning to the session
            // restores exactly what the user had typed.
            if roomActive, let key = Self.draftKeyToKeep(
                loaded: loadedDraftKey,
                loadedClearCount: loadedDraftClearCount,
                storeClearCount: draftStore.clearCount(for: loadedDraftKey?.dashboard)
            ) {
                saveDraft(for: key)
            }
        }
        .onChange(of: updates.inputs.takesText) { _, takesText in
            // The sheet has no room for the composer's notices; the inline
            // composer explains why it is locked.
            if !takesText { isShowingFullEditor = false }
        }
        .onChange(of: updates.inputs.isEnabled) { _, enabled in
            if enabled { applyFocusRequest(chat.composerFocusRequest) }
        }
        .onChange(of: updates.inputs.restoreRequests) { _, _ in
            applyComposerRestoreRequests()
        }
        .onChange(of: updates.inputs.isVoiceInUse) { _, inUse in
            // Voice took the microphone: dictation steps aside.
            guard inUse else { return }
            dictation.cancel()
        }
    }

    private func sessionStage(_ content: AnyView) -> some View {
        content
        .task(id: chat.composerWaitsForResync) {
            resyncOutlastedGrace = false
            guard chat.composerWaitsForResync else { return }
            try? await Task.sleep(for: ResyncGrace.duration)
            guard !Task.isCancelled else { return }
            resyncOutlastedGrace = true
        }
        .onAppear { keepSettledLook(currentLook) }
        .onChange(of: currentLook) { _, look in keepSettledLook(look) }
        .onChange(of: scenePhase) { _, phase in
            // The app leaving the screen may be the last this composer
            // sees: a quit, or iOS stopping Conduit, ends it with no
            // disappear. Its field lands in the store, which keeps it
            // between runs (issue 4311); it stays in the field too.
            guard phase != .active, let key = Self.draftKeyToKeep(
                loaded: loadedDraftKey,
                loadedClearCount: loadedDraftClearCount,
                storeClearCount: draftStore.clearCount(for: loadedDraftKey?.dashboard)
            ) else { return }
            saveDraft(for: key)
            draftStore.flush()
        }
        .onDisappear {
            dictation.cancel()
            // A transcript paste still waiting for focus belongs to this chat.
            ReturnKeyTextView.cancelPendingPaste()
            // The recorder is shared: a pane's composer closing leaves the
            // chat on screen's recording alone, and one sent goes on.
            if writesToChatOnScreen, voiceMessages.isActive, !voiceMessages.isSending, !voiceMessages.isSendRequested {
                voiceMessages.leaveChat()
            }
            collapseTask?.cancel()
            collapseTask = nil
            // Dependable second hook: whether this view leaves for a room
            // or the chat is closed (Back, another chat from the list), the
            // field lands in the app-lifetime store under the draft it
            // holds. A sign-out or server switch cleared the store on
            // purpose, so nothing goes back in after one.
            if let key = Self.draftKeyToKeep(
                loaded: loadedDraftKey,
                loadedClearCount: loadedDraftClearCount,
                storeClearCount: draftStore.clearCount(for: loadedDraftKey?.dashboard)
            ) {
                saveDraft(for: key)
            }
        }
    }

    private func readsStage(_ content: AnyView) -> some View {
        content
        // A session resume can complete before the gateway has refreshed its
        // context accounting. Recheck once the active composer is on screen,
        // rather than making the user open the context sheet to populate it.
        // The ring's plan-limits dot reads on the chat's open, a provider change
        // and a reply's start and end, at its own slower pace (issue 3847).
        .task(id: PlanLimitsReadKey(
            sessionID: updates.inputs.activeSessionId,
            provider: updates.inputs.runtime.provider,
            running: updates.inputs.turnState.isRunning,
            // The chat's own connection: a far chat's kept one coming back reads again.
            connected: updates.inputs.isConnected
        )) {
            // The ring's dot is the chat on screen's.
            guard writesToChatOnScreen else { return }
            await appState.refreshPlanLimits(maxAge: AppState.planLimitsRingMaxAge, afterChatOnScreen: true)
            // Cancelled as the chat changed: the next one's asks for itself.
            guard !Task.isCancelled else { return }
            await appState.readReasoningLevelsWhereChatRuns()
        }
        .task(id: updates.inputs.draftKeyOnScreen) {
            // A voice message Conduit stopped before it went is offered
            // again in its chat (issue 4223). The recorder is shared: only
            // the chat on screen's composer brings it back.
            guard writesToChatOnScreen else { return }
            appState.restoreKeptVoiceMessage()
        }
        .task(id: updates.inputs.activeSessionId) {
            let sessionID = chat.activeSessionId
            guard sessionID != nil else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, chat.activeSessionId == sessionID else { return }
            await chat.refreshContextUsage()
        }
        .fileImporter(
            isPresented: $showDocumentPicker,
            allowedContentTypes: [.data],
            allowsMultipleSelection: true,
            onCompletion: { result in
                let origin = documentImportContext
                handleDocumentSelection(result, startedIn: origin)
                clearDocumentImportContextIfCurrent(origin)
            }
        )
        .fullScreenCover(isPresented: $showCamera, onDismiss: { cameraImportContext = nil }) {
            CameraCapture(
                videoLimitMegabytes: attachmentLimitMegabytes,
                onPhoto: { image in
                    handleCapturedPhoto(image, startedIn: cameraImportContext)
                },
                onVideo: { recording in
                    handleRecordedVideo(recording, startedIn: cameraImportContext)
                }
            )
            .ignoresSafeArea()
        }
    }

    /// The chat on screen's Predictive strip, or a kept chat's own (stage 4c,
    /// asked by KeptChatPredictiveWatcher outside this composer); it grows in
    /// and folds away on its own short ease (PredictiveRow).
    @ViewBuilder private var predictiveStrip: some View {
        if let kept = chat as? KeptComposerChat {
            PredictiveRow(store: kept.chat.state.predictive, appState: appState, keptChat: kept.chat)
                .padding(.top, 2)
        } else if writesToChatOnScreen {
            PredictiveRow(store: appState.predictive, appState: appState)
                .padding(.top, 2)
        }
    }

    fileprivate var composerContent: some View {
        chromeStage(AnyView(composerStack))
    }

    private var composerStack: some View {
        VStack(spacing: 0) {
            if showsStateNotice {
                stateNotice
            }

            if let notice = chat.composerNotice {
                composerNoticeLine(notice)
            }

            goalPauseNotice

            UndeliveredDictationNotice(
                inbox: dictationClips,
                identity: dictationClipIdentity,
                delivering: chat.dictationClipsOnTheirWay,
                onRetry: retryDictationClip
            )

            if chat.isCompressingActiveSession {
                compressingNotice
            }

            if updates.inputs.isCheckingSend {
                sendingNotice
            }

            if let takeover = shownTakeover {
                chatTakeoverNotice(takeover)
            }

            if let composerErrorMessage, !composerErrorMessage.isEmpty {
                pasteErrorNotice(composerErrorMessage)
            }

            if !correctionOffer.isEmpty {
                DictationCorrectionOfferNotice(offer: $correctionOffer)
            }

            if let replyReference {
                quoteChips(replyReference)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
            }

            if !attachments.isEmpty || pendingScreenshot != nil || isStagingDrop {
                attachmentStrip
            }

            if showsSlashSuggestionList {
                SlashSuggestionsOverlay(
                    commands: filteredSlashCommands,
                    highlighted: suggestionHighlight,
                    onSelected: { cmd in pickSlashSuggestion(cmd) }
                )
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .transition(.conduitSlide(edge: .bottom, reduceMotion: reduceMotion))
            }

            if !showsSlashSuggestionList && !mentionCandidates.isEmpty {
                MentionSuggestionList(candidates: mentionCandidates, highlighted: suggestionHighlight) { candidate in
                    pickMentionSuggestion(candidate)
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .transition(.conduitSlide(edge: .bottom, reduceMotion: reduceMotion))
            }

            // Predictive's guesses, in the top of the box, over the field
            // (Eric 2026-12-16, mockup F; off unless turned on in Settings > Chat).
            predictiveStrip

            // A voice message being recorded or previewed takes the field's
            // place; the draft waits underneath. The mic that holds it stays
            // where it was, under the finger (issue 4082).
            //
            // The field spans the card; every control sits in the row below
            // it, so a long draft wraps across the full width (#335).
            // Resting (V2), attach and the mic sit beside the field and the
            // row waits.
            AnyView(composerFieldRow)

            // A recording or preview hides the row, but for the mic that
            // holds a recording there.
            if !rests && (!showsVoiceMessage || micHoldsVoiceMessage) {
                controlsRow
                    .transition(.conduitSlide(edge: .bottom, reduceMotion: reduceMotion))
            }
        }
    }

    private func chromeStage(_ content: AnyView) -> some View {
        content
        .background(composerFoundation, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .background { SentBubbleOrigin() }
        .overlay {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .strokeBorder(composerStroke, lineWidth: 1)
        }
        .opacity(chat.turnState == .unsupportedGateway ? 0.7 : 1)
        .animation(ConduitMotion.transition, value: action)
        // Send and the mic give way to dictation's Stop, and come back.
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: dictationHoldsSendSlot)
        .preferredColorScheme(appState.themePreference.colorScheme)
        .sheet(item: $repairContext) { context in
            ConnectionRepairSetupSheet(context: context)
                .environmentObject(appState)
        }
        .sheet(item: $editingQuote) { target in
            if let quotes = replyReference?.quotes, quotes.indices.contains(target.index) {
                let otherQuotesHaveComment = quotes.enumerated().contains { idx, item in
                    idx != target.index && item.hasComment
                }
                let screenshotCounts = pendingScreenshot != nil && !chat.turnState.isRunning
                let hasFiles = !attachments.isEmpty || screenshotCounts
                let canSendWithoutComment = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || hasFiles
                    || otherQuotesHaveComment
                let carriesQuote = ComposerReplyReference.appliesToDraft(text, hasAttachments: hasFiles)
                    && (!chat.composerWaitsForChat || Self.slashPrefix(in: text) == nil)
                let sheetAction = chat.composerAction(hasText: true, hasAttachments: hasFiles)
                let canSendNow = chat.composerTakesText
                    && !isStagingDrop
                    && !(dictation.isDictating || dictation.isStarting || dictation.isTranscribing)
                    && carriesQuote
                    && (!chat.composerWaitsForChat || !hasFiles)
                    && ComposerReturnKey.canSubmit(action: sheetAction)
                ComposerQuoteCommentSheet(
                    number: target.index + 1,
                    quote: quotes[target.index],
                    onSave: { comment in
                        replyReference = replyReference?.commenting(comment, at: target.index)
                    },
                    onRemove: {
                        withAnimation(reduceMotion ? nil : ConduitMotion.response) {
                            replyReference = replyReference?.removingQuote(at: target.index)
                        }
                    },
                    canSendWithoutComment: canSendWithoutComment,
                    onSend: canSendNow ? { comment in
                        replyReference = replyReference?.commenting(comment, at: target.index)
                        submit()
                    } : nil
                )
            }
        }
        // The passages quoted here are marked in their replies, and a
        // mark's tap opens its comment (desktop issue 1672).
        .onAppear { publishQuoteMarks() }
        .onChange(of: replyReference) { _, _ in publishQuoteMarks() }
        .onDisappear {
            ComposerQuoteMarks.publish(owner: quoteMarksOwner, reference: nil, open: { _ in })
        }
    }

    /// The field and, resting, the attach and mic buttons and Stop beside it.
    @ViewBuilder private var composerFieldRow: some View {
        let restingHasTrailingControl = rests && (showsMic || (looksStopOnly && (!showsVoiceMessage || micHoldsVoiceMessage)))
        HStack(spacing: Self.restingRowSpacing) {
            if rests && !showsVoiceMessage {
                // Capped as in the controls row: at accessibility
                // sizes its button chrome grew and left the field
                // a few letters a line.
                attachmentButton
                    .conduitFixedGlyph()
                    .transition(.opacity)
            }
            if showsVoiceMessage {
                VoiceMessageBar(recorder: voiceMessages) {
                    sendVoiceMessage { await appState.sendRecordedVoiceMessage(files: $0) }
                }
                .transition(.opacity)
            } else {
                composerField
            }
            // Resting, the mic stays in reach: it needs no tap on the
            // field first. Dictating expands the composer, whose
            // controls row has the same button.
            if rests && showsMic {
                // Spaced like the controls row: each control's 6 pt
                // hit padding keeps the 44 pt targets clear of the
                // field and Stop.
                micButton
                    .conduitFixedGlyph()
                    .padding(.leading, 2)
                    .transition(.opacity)
            }
            // Its look held through a short resync (`lookAction`);
            // its tap acts on the live action only.
            // Kept beside a recording held on the mic, so the mic stays
            // under the finger.
            if rests && looksStopOnly && (!showsVoiceMessage || micHoldsVoiceMessage) {
                // Without the mic beside it, its 6 pt hit padding
                // ends at the field's edge, so a tap in the field
                // never stops the turn (#2657); beside the mic, the
                // two controls' hit paddings make the 12 pt gap.
                trailingSlot
                    .conduitFixedGlyph()
                    .transition(.opacity)
            }
        }
        .padding(.leading, showsVoiceMessage ? 0 : 6)
        .padding(.trailing, restingHasTrailingControl ? 4 : (showsVoiceMessage ? 0 : 6))
        .padding(.vertical, rests && !showsVoiceMessage ? 6 : 0)
        .padding(.top, rests || showsVoiceMessage ? 0 : 6)
    }

    private func publishQuoteMarks() {
        ComposerQuoteMarks.publish(owner: quoteMarksOwner, reference: replyReference) { number in
            guard let count = replyReference?.quotes.count, number >= 1, number <= count else { return }
            editingQuote = ComposerQuoteEditTarget(index: number - 1)
        }
    }

    private var composerField: some View {
        ZStack(alignment: .topLeading) {
            let currentEditorIdentity = editorIdentity
            if text.isEmpty {
                ComposerPlaceholderText(
                    text: heldLook?.placeholder ?? chat.composerPlaceholder,
                    short: heldLook?.shortPlaceholder ?? chat.composerShortPlaceholder
                )
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    // Gone with the first keystroke. The send button's
                    // spring would otherwise fade it out under the words
                    // being typed.
                    .transition(.identity)
            }
            ComposerPasteTextView(
                text: $text,
                isFocused: $isFocused,
                measuredHeight: $composerTextHeight,
                enabled: chat.composerTakesText,
                onPastedImage: { pastedImage in
                    handlePastedImage(pastedImage, editorIdentity: currentEditorIdentity)
                },
                onPastedImageError: { message in
                    handlePastedImageError(message, editorIdentity: currentEditorIdentity)
                },
                editorIdentity: editorIdentity,
                // A composer locked for anything but a read back takes no
                // drop, as its Attach menu is off then (the chat around it
                // doesn't either).
                onDroppedFiles: takesAttachments ? { providers in
                    guard currentEditorIdentity == editorIdentity else { return }
                    handleDroppedFiles(providers)
                } : nil,
                onLongTextPaste: { pasted, fitsField in
                    // A field already replaced: nowhere for it to go.
                    guard currentEditorIdentity == editorIdentity else { return fitsField ? .field : .refused }
                    return attachLongPaste(pasted, fitsField: fitsField)
                },
                programmaticRevision: composerRevision,
                programmaticCursorAtEnd: composerCursorAtEnd,
                returnKeySends: returnKeySends,
                // May lag one render behind fast typing; the safe
                // failure mode is newline insertion, and
                // submitFromReturnKey() re-checks the live gate.
                canSubmitFromReturn: returnKeysReachChat && (ComposerReturnKey.canSubmit(action: action) || dictationHoldsSendSlot),
                onSubmitFromReturn: { submitFromReturnKey() },
                suggestionKeys: suggestionKeys,
                onUserEdit: {
                    // Typed here: no later change matching dictation's last
                    // write is dictation's.
                    dictatedDraft = nil
                    chat.noteComposerUserEdit()
                    // Typing ends a dictation: its next result would rewrite
                    // the draft from where it began and drop the keystrokes.
                    // The words so far stay.
                    dictation.yieldToTyping()
                }
            )
            .id(editorIdentity)
            .padding(.leading, 5)
            // Room for the expand icon, so the text wraps before it.
            .padding(.trailing, showsFullEditorButton ? 40 : 5)
            .frame(height: fieldTextHeight)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .overlay(alignment: .topTrailing) {
            if showsFullEditorButton {
                Button {
                    Haptics.selection()
                    // A dictation carries on into the sheet, which has its
                    // own dictate button.
                    isFocused = false
                    isShowingSlashSuggestions = false
                    isShowingFullEditor = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!chat.composerTakesText)
                .accessibilityLabel(Text("Expand editor"))
                .accessibilityIdentifier("composer.expand-editor")
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : ConduitMotion.response, value: showsFullEditorButton)
        .sheet(isPresented: $isShowingFullEditor, onDismiss: {
            // The inline editor only takes programmatic changes, so hand it
            // what was written in the sheet, cursor at the end. An unchanged
            // draft keeps the cursor where it was.
            replaceComposerText(text, cursorAtEnd: true)
            // Typing a slash command in the sheet arms suggestions the sheet
            // never shows; they'd pop up over the unfocused inline field.
            isShowingSlashSuggestions = false
            if focusesAfterFullEditor {
                focusesAfterFullEditor = false
                isFocused = true
            }
        }) {
            ComposerFullEditor(
                text: $text,
                placeholder: heldLook?.placeholder ?? chat.composerPlaceholder,
                enabled: chat.composerTakesText,
                onUserEdit: { edited in
                    // Dictation writing the draft is not typing.
                    // Dictation's last write can be reported after it has
                    // finished, so this doesn't ask whether it is still running.
                    guard ComposerDictation.isTyping(edited, dictationWrote: dictatedDraft) else { return }
                    // Spent: the same text typed again by hand is typing.
                    dictatedDraft = nil
                    chat.noteComposerUserEdit()
                    // As inline: typing ends a dictation, keeping its words.
                    dictation.yieldToTyping()
                },
                onCollapse: { isShowingFullEditor = false },
                canSubmitFromReturn: ComposerReturnKey.canSubmit(action: action) || dictationHoldsSendSlot,
                onSubmitFromReturn: { submitFromReturnKey() },
                // Off while the composer is locked, as on the chat itself.
                onDropFiles: takesAttachments ? { providers in handleDroppedFiles(providers) } : nil,
                onLongTextPaste: { attachLongPaste($0, fitsField: $1) },
                attachments: {
                    // The sheet covers the line over the field, and sends too.
                    goalPauseNotice
                    // A drop on the editor that left files out says so here,
                    // not only behind the sheet.
                    if let composerErrorMessage, !composerErrorMessage.isEmpty {
                        pasteErrorNotice(composerErrorMessage)
                    }
                    if let replyReference {
                        quoteChips(replyReference)
                            .padding(.horizontal, 12)
                            .padding(.top, 6)
                    }
                    if !attachments.isEmpty || pendingScreenshot != nil || isStagingDrop {
                        attachmentStrip
                    }
                },
                dictateButton: {
                    if !dictationHoldsSendSlot { dictateButton }
                },
                actionButton: {
                    if dictationHoldsSendSlot {
                        ComposerDictationStopButton(dictation: dictation, identifier: "composer.fullEditor.dictation.stop")
                    } else {
                        composerActionButton
                    }
                }
            )
            .preferredColorScheme(appState.themePreference.colorScheme)
        }
    }

    private var showsFullEditorButton: Bool {
        Self.showsFullEditorButton(measuredHeight: fieldTextHeight, restingHeight: restingTextHeight)
    }

    private var fieldTextHeight: CGFloat {
        Self.textFrameHeight(measured: composerTextHeight, resting: restingTextHeight, draftIsEmpty: text.isEmpty)
    }

    /// The field has focus and takes text. While typing is off (a sync or
    /// reconnect) the field keeps the wish for focus to take it back
    /// (issue 2208), but nobody is typing: the call bar shows, mentions
    /// hide and a resting composer may rest.
    private var isTyping: Bool {
        isFocused && chat.composerTakesText
    }

    /// Anything that needs the full composer: focus, a draft, an
    /// attachment, a reply, dictation, steering a running turn, a notice, or
    /// a control's sheet. A running turn's Stop alone fits the resting bar.
    private var composerInUse: Bool {
        let hasDraft = isTyping || hasText || !attachments.isEmpty || pendingScreenshot != nil
            || replyReference != nil || isShowingFullEditor
        let isDictating = dictation.isDictating || dictation.isStarting || dictation.isTranscribing
        let turnControl = Self.turnControlExpandsComposer(action: action, restsWhenIdle: restsWhenIdle)
        let hasNotice = showsStateNotice || chat.composerNotice != nil || chat.isCompressingActiveSession
            || updates.inputs.isCheckingSend
            || shownTakeover != nil || composerErrorMessage != nil || !correctionOffer.isEmpty
            || !dictationClips.offered(for: dictationClipIdentity, delivering: chat.dictationClipsOnTheirWay).isEmpty
        let pickerUp = showAttachmentMenu || showDocumentPicker || showCamera
        let sheetUp = appState.showModelPicker || appState.showContextSheet || appState.showAgentsSheet
        return hasDraft || isDictating || turnControl || hasNotice || pickerUp || sheetUp || showsVoiceMessage
    }

    /// This chat's voice message, recording or ready to send.
    private var showsVoiceMessage: Bool {
        voiceMessages.isActive && voiceMessages.sessionID == updates.inputs.activeSessionId
    }

    /// Steer and interrupt live in the controls row. Stop does too in the
    /// classic layout, but V2 keeps it in the resting bar, so the big voice
    /// button beside it can start a call while Hermes replies (#762).
    static func turnControlExpandsComposer(action: ComposerAction, restsWhenIdle: Bool) -> Bool {
        switch action {
        case .steer, .interrupt, .queue: return true
        case .stop: return !restsWhenIdle
        case .send, .unavailable: return false
        }
    }

    private var typesInPlace: Bool {
        Self.hidesMinimisedCallBar(
            restsWhenIdle: restsWhenIdle,
            isTyping: isTyping,
            hasText: hasText,
            keepsFocusAfterSend: ComposerLayout.keepsFocusAfterSend()
        )
    }

    /// The minimised call bar above a V2 composer hides only while someone
    /// types. A running turn, a notice or a draft left unfocused keeps it,
    /// so a call minimised in a chat can always be brought back (#695).
    /// Where the field keeps focus after a send (a Mac, a hardware
    /// keyboard: `ComposerLayout.keepsFocusAfterSend`), focus alone isn't
    /// typing: the bar hides only while the field holds words.
    static func hidesMinimisedCallBar(
        restsWhenIdle: Bool,
        isTyping: Bool,
        hasText: Bool = true,
        keepsFocusAfterSend: Bool = false
    ) -> Bool {
        restsWhenIdle && isTyping && (hasText || !keepsFocusAfterSend)
    }

    /// V2's resting composer: attach and the placeholder in a slim bar.
    /// A press on the voice message mic keeps the layout it began in.
    private var rests: Bool {
        voiceMessagePressRests ?? (restsWhenIdle && !staysExpanded && !inUseOrHeld)
    }

    /// What animates the bar open and closed. The layout rule changing (a
    /// chat's first measured width, a window resized) switches it at once.
    private var inUseOrHeld: Bool {
        composerInUse || holdsExpanded
    }

    /// V2's composer that stays expanded: the round call button stays
    /// beside it, so its own call (the waveform) gives way to it. On a
    /// Mac the call is in the chat's header instead (`roundButtonBeside`),
    /// and the waveform still gives way to it.
    private var keepsVoiceButtonBeside: Bool {
        writesToChatOnScreen && restsWhenIdle && staysExpanded
    }

    /// The round call button stands beside the composer: not on a Mac,
    /// which calls from the header (issue 1534).
    private var roundButtonBeside: Bool {
        ChatVoiceButtonAction.roundButtonBeside()
    }

    /// The composer's trailing inset: the round button's spot (84 pt)
    /// where it stands beside a resting composer or one that stays
    /// expanded; else the 16 pt the leading side has there.
    static func trailingInset(keepsButtonSpot: Bool, roundButtonBeside: Bool, restsWhenIdle: Bool) -> CGFloat {
        if keepsButtonSpot && roundButtonBeside { return 84 }
        if keepsButtonSpot { return 16 }
        return restsWhenIdle ? 12 : 14
    }

    private func composerUseChanged(_ inUse: Bool) {
        collapseTask?.cancel()
        if inUse {
            holdsExpanded = true
            return
        }
        guard holdsExpanded else { return }
        collapseTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            collapseTask = nil
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { holdsExpanded = false }
        }
    }

    /// Attach, model and session status on the left; dictate and the
    /// voice/send slot on the right, like the Codex composer (#335).
    /// The round controls match the context ring, leaving the model chip
    /// more width (#466).
    static let controlSize: CGFloat = 32
    /// The visual gap between two round controls side by side.
    static let controlSpacing: CGFloat = 12
    /// Half the gap around each control's visual face, giving every control a
    /// real 44 pt layout frame (`controlHitSize`) so iOS 26's `.glassEffect`
    /// and `HostingUIButton` never clip taps back to 32 pt (issues 2525, 3933).
    static let controlHitPadding: CGFloat = controlSpacing / 2
    /// The real tap-target size of every round composer control (44 pt).
    static let controlHitSize: CGFloat = controlSize + controlSpacing
    /// The resting row's gap between the field and its controls (each control
    /// already carries `controlHitPadding` around its 32 pt face).
    static let restingRowSpacing: CGFloat = 0
    /// A notice's 28 pt dismiss glyph taps at 44 pt (issue 2525).
    static var dismissHitShape: some Shape { Rectangle().inset(by: -8) }


    private var controlsRow: some View {
        HStack(spacing: 8 - Self.controlHitPadding) {
            attachmentButton

            if writesToChatOnScreen {
                modelButton
            } else {
                keptChatModelChip
            }

            // Each round control carries `controlHitPadding` around its 32 pt
            // face (44 pt real frame), so spacing 0 keeps 12 pt between faces
            // with zero overlap between hit targets (issues 2525, 3933).
            HStack(spacing: 0) {
                if writesToChatOnScreen, let callID = appState.activeVoiceCallSessionID, appState.canResumeVoiceCall {
                    resumeVoiceCallButton(callID)
                }

                if writesToChatOnScreen {
                Button {
                    Haptics.selection()
                    appState.showContextSheet = true
                } label: {
                    ContextRingView(percent: chat.chatRuntimeState.contextPercent, planAlert: updates.inputs.planAlert?.alert)
                        .frame(width: Self.controlSize, height: Self.controlSize)
                        .padding(Self.controlHitPadding)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(ContextRingAccessibility(percent: chat.chatRuntimeState.contextPercent, planAlertText: updates.inputs.planAlert?.text))
                } else {
                    // A chat beside the open one: its ring reads, and its
                    // breakdown is its own column's (Eric 2026-12-05).
                    ContextRingView(percent: chat.chatRuntimeState.contextPercent, planAlert: updates.inputs.planAlert?.alert)
                        .frame(width: Self.controlSize, height: Self.controlSize)
                        .padding(Self.controlHitPadding)
                        .accessibilityElement(children: .ignore)
                        .modifier(ContextRingAccessibility(percent: chat.chatRuntimeState.contextPercent, planAlertText: updates.inputs.planAlert?.text))
                        .accessibilityIdentifier("composer.contextRing.readOnly")
                }

                if writesToChatOnScreen, appState.activeAgents > 0 {
                    Button {
                        Haptics.selection()
                        appState.showAgentsSheet = true
                    } label: {
                        Label("\(appState.activeAgents)", systemImage: "person.2")
                            .scaledFont(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.conduitAccent)
                            .frame(minWidth: Self.controlSize, minHeight: Self.controlSize)
                            .padding(Self.controlHitPadding)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityShowsLargeContentViewer {
                        Label(
                            AppLocalization.string("Delegate agents, \(Int(appState.activeAgents)) active", table: .chat),
                            systemImage: "person.2"
                        )
                    }
                    .accessibilityLabel(AppLocalization.string("Delegate agents, \(Int(appState.activeAgents)) active", table: .chat))
                }

                if showsMic {
                    micButton
                }

                // Not while a voice message records: it sends with its mic.
                trailingSlot
                    .disabled(showsVoiceMessage)
            }
        }
        .padding(.horizontal, 10 - Self.controlHitPadding)
        .padding(.top, 6)
        .padding(.bottom, 10)
        // Seven controls share one row of fixed 32 pt circles; past this
        // size the model chip shrinks to nothing and glyphs spill out.
        // The typed text above still follows the full Text Size.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    /// Why the composer is locked. While the chat on screen is on its way
    /// the composer takes a message anyway, so the line about syncing
    /// stays away; an error or a repair still shows. An unlocked composer
    /// shows an error too: a send that failed says why, rather than its
    /// words coming back with nothing said (issue 2095).
    private var showsStateNotice: Bool {
        let hasError = !(shownError ?? "").isEmpty
        guard !chat.composerIsEnabled, heldLook == nil else { return hasError }
        guard chat.composerWaitsForChat else { return true }
        return hasError || showsRepairConnection
    }

    /// The syncing line, only while the composer is locked for it.
    /// Not through a resync shorter than `ResyncGrace.duration` (every
    /// return to the app has one): the line came and went on each return.
    private var showsSyncingLine: Bool {
        !chat.composerIsEnabled && !chat.composerWaitsForChat && heldLook == nil
    }

    private var showsRepairConnection: Bool {
        writesToChatOnScreen && appState.showsConnectionRepair
    }

    /// The app's error line and a takeover are the chat on screen's.
    /// Files come in (drop, image paste, a long paste as a file) while the
    /// composer takes a message: a pane's goes to its own chat too.
    /// Files are staged on the phone, so they're taken while the chat is
    /// read back too; Send waits for the chat as for any message then.
    private var takesAttachments: Bool {
        Self.takesAttachments(composerIsEnabled: chat.composerIsEnabled, composerWaitsForResync: chat.composerWaitsForResync)
    }

    static func takesAttachments(composerIsEnabled: Bool, composerWaitsForResync: Bool) -> Bool {
        composerIsEnabled || composerWaitsForResync
    }

    private var shownError: String? { writesToChatOnScreen ? appState.errorMessage : nil }
    private var shownTakeover: ChatTakeoverState? { writesToChatOnScreen ? appState.activeChatTakeover : nil }

    @ViewBuilder
    private var stateNotice: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsSyncingLine {
                // With no network nothing is synchronizing: it says so,
                // with no spinner.
                let offline = !appState.networkPathUsable && chat.turnState != .unsupportedGateway
                HStack(spacing: 8) {
                if offline {
                    Image(systemName: "wifi.slash")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                } else if chat.turnState != .unsupportedGateway {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                Text(chat.turnState == .unsupportedGateway
                     ? AppLocalization.string("Update this Hermes gateway to recover active turns safely.", table: .chat)
                     : offline
                        ? AppLocalization.string("No network connection")
                        : AppLocalization.string("Synchronizing with Hermes before enabling chat controls", table: .chat))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }

            if let error = shownError, !error.isEmpty {
                Text(error)
                    .scaledFont(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Entering repair hands recovery authority to the user; the
            // automatic retry loop stays stopped until the repair reconnects
            // or the user retries manually.
            if showsRepairConnection {
                Button {
                    Haptics.light()
                    repairContext = appState.beginConnectionRepair()
                } label: {
                    Label("Repair Connection", systemImage: "wrench.and.screwdriver")
                        .scaledFont(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 34)
                }
                .buttonStyle(.bordered)
                .tint(.conduitAccent)
                .accessibilityIdentifier("composer.repair-connection")
                .accessibilityLabel("Repair Connection")
                .accessibilityHint("Test and fix the failed connection, then reconnect")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    /// Offered when Hermes refused a send because Hermes Desktop or a
    /// terminal owns this chat (#304). Taking over waits for a reply running
    /// there to finish, then sends the draft again.
    private func chatTakeoverNotice(_ takeover: ChatTakeoverState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                switch takeover.phase {
                case .waiting:
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Waiting to take this chat over"))
                case .failed, .heldHere, .unavailable:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                case .offered, .ready:
                    Image(systemName: takeover.owner == .otherBot ? "person.2" : "desktopcomputer")
                        .foregroundStyle(.secondary)
                }
                Text(Self.chatTakeoverMessage(takeover))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button {
                    Haptics.selection()
                    appState.dismissChatTakeover()
                } label: {
                    Image(systemName: "xmark")
                        .scaledFont(.caption.weight(.semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Self.dismissHitShape)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(takeover.phase == .waiting
                    ? AppLocalization.string("Stop waiting", table: .chat)
                    : AppLocalization.string("Dismiss"))
            }

            switch takeover.phase {
            case .offered, .failed:
                Button {
                    Haptics.light()
                    appState.takeOverChat()
                } label: {
                    Label("Take over this chat", systemImage: "arrow.down.to.line")
                        .scaledFont(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 34)
                }
                .buttonStyle(.bordered)
                .tint(.conduitAccent)
                .accessibilityIdentifier("composer.take-over-chat")
                .accessibilityHint("Makes Conduit the app for this chat, then sends your message")
            case .waiting, .ready, .heldHere, .unavailable:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    static func chatTakeoverMessage(_ takeover: ChatTakeoverState) -> String {
        switch takeover.phase {
        case .offered:
            return takeover.openElsewhereMessage
        case .waiting:
            return takeover.takingOverMessage
        case .ready:
            return AppLocalization.string("This chat is yours now. Send your message again.", table: .chat)
        case .failed(let message), .unavailable(let message):
            return message
        case .heldHere:
            return ChatTakeoverState.heldHereMessage
        }
    }

    /// The chat is Conduit's now: send the refused draft again, exactly as
    /// the Send button would. After a takeover the user tapped, or one
    /// whose kept message Conduit couldn't send itself (another chat was
    /// open, or the composer was locked), so its words came back here. When
    /// that can't happen here (another chat is open, the composer isn't
    /// offering Send, or its draft isn't the refused message, as after a
    /// refused voice turn), the ready notice stays and asks the user to send
    /// again.
    private func resendAfterChatTakeover() {
        guard let takeover = shownTakeover, takeover.phase == .ready,
              case .send = action else { return }
        // The refused text carried the quoted reply, if one was attached.
        let outbound = ComposerReplyReference.outboundText(
            text.trimmingCharacters(in: .whitespacesAndNewlines),
            hasAttachments: !attachments.isEmpty,
            replyingTo: replyReference
        )
        guard takeover.isRefusedMessage(outbound, hasAttachments: !attachments.isEmpty) else { return }
        // A drop still staging holds the resend; the ready notice stays so
        // Send can go once it's in (issue 3637).
        guard !isStagingDrop else { return }
        appState.dismissChatTakeover()
        submit()
    }

    /// Small in-flight affordance for the dedicated `session.compress` RPC
    /// (manual compression is LLM-bound and can take minutes). Upstream
    /// exposes no incremental compression progress, so this is deliberately
    /// just a spinner and a label.
    private var compressingNotice: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text(AppLocalization.string("Compressing…", table: .chat))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
    }

    /// A sent message checking Hermes before it shows (#1401): the field
    /// is empty, so this says it's on its way.
    private var sendingNotice: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text(AppLocalization.string("Sending…"))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("composer.sending")
    }

    private func pasteErrorNotice(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .scaledFont(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if message == Self.cameraAccessMessage {
                Button("Open Settings") {
                    composerErrorMessage = nil
                    SystemSettings.open(.camera)
                }
                .scaledFont(.caption.weight(.semibold))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    /// Scrolls inside the composer card: clipped to the card's width so a
    /// long row never runs past its rounded edges or off-screen (#334).
    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // A drop still staging says so, since Send waits for it (issue 3637); first, so
                // chips filling the strip never push it out of sight.
                if isStagingDrop {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(AppLocalization.string("Attaching…"))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 4)
                    .accessibilityElement(children: .combine)
                }
                if let pendingScreenshot {
                    ComposerAttachmentChip(
                        attachment: pendingScreenshot,
                        canRemove: chat.composerIsEnabled
                    ) {
                        appState.discardPendingScreenshot(forSession: chat.activeSessionId)
                    }
                    if appState.canMoveComposerScreenshotToNewChat {
                        ScreenshotNewChatButton(placement: .composer, action: moveScreenshotToNewChat)
                    }
                }
                ForEach(attachments) { attachment in
                    ComposerAttachmentChip(
                        attachment: attachment,
                        // A file staged while the chat is read back can go again.
                        canRemove: takesAttachments,
                        pastedText: chat.composerIsEnabled ? pastedTextActions(for: attachment.id) : nil
                    ) {
                        attachments.removeAll { $0.id == attachment.id }
                        Self.discardStagedFile(attachment)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .frame(maxWidth: .infinity)
        .clipShape(Rectangle())
    }

    private var attachmentButton: some View {
        Menu {
            if CameraCapture.isAvailable {
                Button {
                    openCamera()
                } label: {
                    Label("Camera", systemImage: "camera")
                }
            }
            Button {
                openPhotoLibraryPicker()
            } label: {
                Label("Photo Library", systemImage: "photo")
            }
            Button {
                documentImportContext = asyncAttachmentContext
                showDocumentPicker = true
            } label: {
                Label("Document", systemImage: "doc")
            }
            // V2 keeps the chat's folder in ⋯ › Artifacts (#1389); the
            // drawer shell has no Artifacts, so it stays here.
            // The chat on screen's folder: not offered beside it.
            if !V2ShellPreference.isOn, writesToChatOnScreen {
                Button {
                    Haptics.selection()
                    appState.openWorkspace()
                } label: {
                    Label("Workspace", systemImage: "folder")
                }
            }
            // The other bots, for a tag without typing `@` (the same tag
            // the @ list inserts; the chat's own bot is left out).
            let bots = chat.composerMentionCandidates
            if !bots.isEmpty {
                Menu {
                    ForEach(bots) { candidate in
                        Button {
                            mention(candidate)
                        } label: {
                            // Two bots can share a title; the tag tells them apart.
                            Text(verbatim: candidate.title)
                            Text(verbatim: "@\(candidate.tag)")
                        }
                    }
                } label: {
                    Label(AppLocalization.string("Mention a Bot", table: .chat), systemImage: "at")
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .medium))
                .frame(width: Self.controlSize, height: Self.controlSize)
                .conduitGlassControl(cornerRadius: Self.controlSize / 2, tint: .conduitAccent.opacity(0.08), interactive: false)
                .padding(Self.controlHitPadding)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("Attach"))
        // Open while Hermes replies: the files go as Queue (#1146), and
        // while the chat is read back: they wait in the draft.
        .disabled(!takesAttachments)
        .accessibilityShowsLargeContentViewer {
            Label("Attach", systemImage: "plus")
        }
    }

    /// What the single trailing slot of the input row holds.
    enum TrailingControl: Equatable {
        case voice
        case action
        /// A dictation is running: a wide Stop until its words are in (#1309).
        case dictation
    }

    /// Voice and send share one trailing slot, like Messages (#194): with
    /// nothing to send the slot offers voice (when it's enabled for the
    /// profile), and any sendable draft or live turn swaps it for the
    /// action button. The slot itself never disappears, so the row keeps
    /// its layout as the first character is typed. Dictation has its own
    /// button beside it (#335). While it dictates, the slot is a wide Stop
    /// in its place, and Send shows up once the words are in (#1309).
    static func trailingControl(
        action: ComposerAction,
        showsVoiceButton: Bool,
        holdsDictation: Bool = false
    ) -> TrailingControl {
        if holdsDictation { return .dictation }
        return action == .unavailable && showsVoiceButton ? .voice : .action
    }

    @ViewBuilder
    private var trailingSlot: some View {
        let control = Self.trailingControl(
            action: lookAction,
            // Beside the open one too: its button opens the chat, then calls.
            showsVoiceButton: appState.showsComposerVoiceButton && !keepsVoiceButtonBeside,
            holdsDictation: dictationHoldsSendSlot
        )
        trailingControlButton(control)
    }

    @ViewBuilder
    private func trailingControlButton(_ control: TrailingControl) -> some View {
        switch control {
        case .voice: voiceButton
        case .action: composerActionButton
        case .dictation: ComposerDictationStopButton(dictation: dictation, glassNamespace: glassNamespace)
        }
    }

    /// Send's slot is dictation's Stop until the words are in (#1309), and
    /// the small mic beside it steps aside meanwhile.
    private var dictationHoldsSendSlot: Bool {
        ComposerDictation.holdsSendSlot(isDictating: dictation.isDictating, isStarting: dictation.isStarting)
    }

    /// With other ways to send, a menu whose tap is the action and whose
    /// touch and hold lists them. A context menu on the button lost the
    /// hold to the button's large content viewer, so a hold sent like a
    /// tap; the menu form has no large content viewer (as ChatTitleControl).
    /// With no other way to send (files on an idle chat, a slash command)
    /// it is that menu still, listing its own action: on some iPhones the
    /// plain button never got the tap while the menu in its place did
    /// (issue 4716). Only Stop and the dimmed look are a plain button.
    @ViewBuilder
    private var composerActionButton: some View {
        let choices = sendChoices
        if !Self.sendsFromMenu(lookAction) {
            Button(action: performComposerAction) {
                composerActionFace
            }
            .buttonStyle(.plain)
            // Through a short resync it keeps its look and takes the tap only
            // to say it sends nothing yet (performComposerAction); nor while
            // a dropped file stages, Stop aside (issue 3637).
            .disabled(lookAction == .unavailable || (isStagingDrop && !stopOnly))
            .accessibilityShowsLargeContentViewer {
                Label {
                    Text(actionTitle ?? accessibilityLabel)
                } icon: {
                    Image(systemName: actionSymbol)
                }
            }
            .accessibilityLabel(accessibilityLabel)
        } else {
            Menu {
                if choices.isEmpty {
                    Button(action: performComposerAction) {
                        Label(accessibilityLabel, systemImage: actionSymbol)
                    }
                    // Only its look is held through a short resync.
                    .disabled(action == .unavailable)
                }
                ForEach(choices) { choice in
                    ComposerSendChoiceButton(
                        store: appState.sessionControl, choice: choice, canPauseGoal: pausesGoal(choice)
                    ) { submit(choice) }
                }
            } label: {
                composerActionFace
            } primaryAction: {
                performComposerAction()
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            // Its sends wait for a staging drop too, Stop aside (issue 3637).
            .disabled(isStagingDrop && !stopOnly)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(choices.isEmpty ? "" : AppLocalization.string("Touch and hold for other ways to send", table: .chat))
            .accessibilityAction(named: Text(accessibilityLabel)) {
                performComposerAction()
            }
            .accessibilityActions {
                ForEach(choices) { choice in
                    ComposerSendChoiceButton(
                        store: appState.sessionControl, choice: choice, canPauseGoal: pausesGoal(choice), isSpoken: true
                    ) { submit(choice) }
                }
            }
        }
    }

    /// Whether the action button is the menu whose tap is the action.
    static func sendsFromMenu(_ action: ComposerAction) -> Bool {
        switch action {
        case .send, .steer, .interrupt, .queue: return true
        case .stop, .unavailable: return false
        }
    }

    private func performComposerAction() {
        // Only Send's look is held through a short resync (VoiceOver can
        // still reach it): it sends nothing until the chat has been read
        // back. The tap is traced, and with files, which wait for the chat
        // itself, it warns as a drop still staging does, rather than
        // nothing happening (issue 4716).
        guard action != .unavailable else {
            SendTrace.shared.begin(SendTrace.tapLabel(
                hasText: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                attachments: attachments.count, screenshot: pendingScreenshot != nil,
                waitsForChat: chat.composerWaitsForChat, stagingDrop: isStagingDrop
            ))
            SendTrace.shared.note("Held: the chat is being read back, and its button only keeps its look")
            if !attachments.isEmpty || pendingScreenshot != nil { Haptics.warning() }
            return
        }
        if stopOnly {
            endInput(keepingFocus: isFocused || isShowingFullEditor, fromFullEditor: isShowingFullEditor)
            isShowingFullEditor = false
            Haptics.warning()
            Task { await chat.cancelCurrent(stopsWorkstream: true) }
        } else {
            submit()
        }
    }

    private var composerActionFace: some View {
        HStack(spacing: 6) {
            Image(systemName: actionSymbol)
                .font(.system(size: looksStopOnly ? 12 : 14, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
            if let actionTitle {
                Text(actionTitle)
                    .scaledFont(.caption.weight(.semibold))
                    .transition(.conduitSlide(edge: .trailing, reduceMotion: reduceMotion))
            }
        }
        .foregroundStyle(lookAction == .unavailable ? Color.secondary.opacity(0.48) : Color.white)
        .frame(minWidth: actionTitle == nil ? Self.controlSize : 86, minHeight: Self.controlSize)
        .padding(.horizontal, actionTitle == nil ? 0 : 4)
        .modifier(composerActionChrome)
        .composerGlassID("composer-action", in: glassNamespace)
        .padding(Self.controlHitPadding)
        .contentShape(Rectangle())
        .animation(ConduitMotion.transition, value: lookAction)
    }

    private var composerActionChrome: ComposerActionChrome {
        ComposerActionChrome(tint: actionSurfaceTint, action: lookAction)
    }

    /// What touch and hold on the action button offers: the busy modes the
    /// tap doesn't use and the side agents (ComposerSendChoice).
    private var sendChoices: [ComposerSendChoice] {
        guard !chat.composerWaitsForChat, pendingScreenshot == nil else { return [] }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let choices = ComposerSendChoice.choices(
            for: action,
            hasAttachments: !attachments.isEmpty,
            // With files, words that start like a command go as a message.
            isSlashCommand: attachments.isEmpty && AppState.parseSlashCommand(trimmed) != nil,
            filesInterrupt: chat.composerFilesInterrupt
        )
        // A pane's composer sends /btw and /background to the chat's own
        // column (AppState+KeptChatSlash.swift): it offers the busy modes alone.
        return writesToChatOnScreen ? choices : choices.filter { $0.slashCommand == nil }
    }

    /// YOLO's amber: the model chip's outline and shield (issue 3729,
    /// desktop 1061; Eric picked the warm outline, 2026-12-02).
    static let yoloAmber = Color(red: 0.85, green: 0.51, blue: 0.17)

    /// The approval mode the chat runs under, for the model chip's mark:
    /// Off while its YOLO is on, else the profile's (Eric, 2026-12-03).
    private var approvalMode: ApprovalMode? {
        ApprovalMode.effective(
            reported: chat.chatRuntimeState.approvalsMode,
            yolo: chat.chatRuntimeState.yolo
        )
    }

    /// A chat beside the open one: its model reads, as on the desktop pane
    /// (desktop#1336); picking one, its effort and the approval mode are
    /// its own column's (Eric 2026-12-05, the pane's full composer). The
    /// approval mark stays off: the mode is its profile's, which this
    /// phone reads only for the chat on screen.
    private var keptChatModelChip: some View {
        Text(chat.chatRuntimeState.model)
            .lineLimit(1)
            .truncationMode(.tail)
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .accessibilityHidden(chat.chatRuntimeState.model.isEmpty)
            .accessibilityShowsLargeContentViewer { Text(chat.chatRuntimeState.model) }
            .accessibilityIdentifier("composer.modelChip.readOnly")
    }

    /// The model and effort, truncating first when the row is crowded.
    private var modelButton: some View {
        HStack(spacing: 2) {
            Button {
                openModelPicker()
            } label: {
                HStack(spacing: 5) {
                    if let approvalMode {
                        // Each approval mode has its mark; Off (or the
                        // chat's own YOLO) takes the warm amber.
                        Image(systemName: approvalMode.symbol)
                            .scaledFont(.caption2.weight(.bold))
                            .foregroundStyle(approvalMode == .off ? AnyShapeStyle(Self.yoloAmber) : AnyShapeStyle(HierarchicalShapeStyle.secondary))
                            .contentTransition(.symbolEffect(.replace))
                            .accessibilityHidden(true)
                    }
                    Text(modelButtonTitle)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // The controls row is capped; touch and hold shows the model large.
            .accessibilityShowsLargeContentViewer {
                Text(modelButtonTitle)
            }
            .accessibilityLabel(modelAccessibilityLabel)

            if !chat.chatRuntimeState.model.isEmpty {
                // The model name gives way first, then the effort.
                reasoningMenu
                    .layoutPriority(1)
            }
        }
        // YOLO on: a warm outline around the model and its effort, the only
        // mark on the composer (Eric, 2026-12-02, desktop 1061).
        .padding(.leading, approvalMode == .off ? 10 : 0)
        .background {
            if approvalMode == .off {
                Capsule()
                    .strokeBorder(Self.yoloAmber.opacity(0.7), lineWidth: 1)
                    .frame(height: 30)
                    .accessibilityHidden(true)
            }
        }
        // /yolo or a mode picked elsewhere can change it with the composer
        // on screen: ease, don't pop.
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: approvalMode)
        .scaledFont(.footnote.weight(.semibold))
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        // The rest of the chip's width still opens the sheet.
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { openModelPicker() }
                .accessibilityHidden(true)
        }
    }

    private func openModelPicker() {
        Haptics.selection()
        appState.showModelPicker = true
    }

    /// One tap to change reasoning, the setting changed most, without opening
    /// the Model sheet. Hermes applies it to the live agent at once. It lists
    /// the levels the chat's model takes; one it runs on that isn't among
    /// them stays on the chip, with nothing checked.
    private var reasoningMenu: some View {
        let current = ReasoningEffortLevel(runtimeEffort: chat.chatRuntimeState.reasoningEffort)
        let levels = updates.inputs.reasoningLevels
        return Menu {
            Picker(
                selection: Binding<ReasoningEffortLevel?>(
                    get: { current.flatMap { levels.contains($0) ? $0 : nil } },
                    set: { level in
                        guard let level, level != current, !appState.isWritingReasoningEffort else { return }
                        Haptics.selection()
                        Task { @MainActor in
                            // The state notice only shows while the composer
                            // is disabled, so report it in the composer's own
                            // notice.
                            if case .failed(let message) = await appState.setReasoningEffort(level.rawValue) {
                                composerErrorMessage = message
                                Haptics.error()
                                UIAccessibility.post(notification: .announcement, argument: message)
                            }
                        }
                    }
                )
            ) {
                ForEach(levels) { level in
                    Text(level.title).tag(Optional(level))
                }
            } label: {
                Text("Reasoning")
            }
        } label: {
            HStack(spacing: 3) {
                Text(ReasoningEffortLevel.displayTitle(for: chat.chatRuntimeState.reasoningEffort))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        // Picks land in order: the next waits for this write.
        .disabled(appState.isWritingReasoningEffort)
        .accessibilityShowsLargeContentViewer {
            Text(ReasoningEffortLevel.displayTitle(for: chat.chatRuntimeState.reasoningEffort))
        }
        .accessibilityLabel(Text("Reasoning"))
        .accessibilityValue(Text(ReasoningEffortLevel.displayTitle(for: chat.chatRuntimeState.reasoningEffort)))
    }

    /// Return-shortcut entry point. Invokes the exact same submission path
    /// as the composer action button, but only for typed-message actions
    /// (send/steer/interrupt): Return never acts as the stop-only control.
    /// While a dictation runs it does what the Stop in Send's place does
    /// instead, and sends nothing (#1309).
    /// The gate is re-checked here so the existing composer action state —
    /// not the text view — stays authoritative. Reports whether the press
    /// was handled (a message went out, a dictation was stopped, or the
    /// Stop is waiting for its words and the press does nothing), so a
    /// declined shortcut press falls back to the text view's default
    /// newline behavior instead of being swallowed.
    @discardableResult
    private func submitFromReturnKey() -> Bool {
        // A Bot Chat on its way covers this chat: the field's gate refreshes
        // a turn later, so check the live state too, and take the key.
        guard appState.botChatComingOverAnother == nil else { return true }
        // So does another chat on its way over a hidden one (issue 4354).
        guard !(writesToChatOnScreen && appState.chatScreenHoldsSends) else { return true }
        // Return stands for Send, which is dictation's Stop while it runs.
        if dictationHoldsSendSlot {
            dictation.tapSlot()
            return true
        }
        guard ComposerReturnKey.canSubmit(action: action) else { return false }
        submit()
        return true
    }

    /// `choice` is a long-press pick for this message only; nil keeps the
    /// action the button shows.
    private func submit(_ choice: ComposerSendChoice? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let tap = SendTrace.shared.begin(SendTrace.tapLabel(
            hasText: !trimmed.isEmpty, attachments: attachments.count, screenshot: pendingScreenshot != nil,
            waitsForChat: chat.composerWaitsForChat, stagingDrop: isStagingDrop
        ))
        // A dropped file still staging would be left out (issue 3637):
        // Send waits for it; typing doesn't.
        guard !isStagingDrop else {
            SendTrace.shared.note("Held: a dropped file is still staging")
            Haptics.warning()
            return
        }
        // Another chat on its way over a hidden one: nothing goes to the
        // hidden chat (issue 4354); the words stay in the field.
        guard !(writesToChatOnScreen && appState.chatScreenHoldsSends) else {
            SendTrace.shared.note("Held: another chat is on its way over this one")
            return
        }
        guard !trimmed.isEmpty || !attachments.isEmpty || pendingScreenshot != nil || hasQuoteComment else {
            SendTrace.shared.note("Held: nothing to send")
            return
        }
        if chat.composerWaitsForChat {
            queueUntilChatIsReady(trimmed)
            return
        }

        // Send waits out a dictation (#1309), but a predicted reply or a
        // resend can still go mid-dictation: the words so far go out, and
        // late results must not refill the emptied field.
        // The send haptic stands for both.
        // A Hermes dictation still transcribing keeps going instead: none
        // of its words were sent, and they land in the emptied field.
        if !dictation.isTranscribing {
            dictation.onFinish = nil
            dictation.cancel()
        }
        let fromFullEditor = isShowingFullEditor
        let wasTyping = isFocused || fromFullEditor
        isShowingFullEditor = false
        let submittedText = text
        // Words typed over the dictation's: offered to remember (issue 4858).
        correctionOffer = draftAsDictated.map { DictationCorrectionLearner.candidates(dictated: $0, sent: submittedText) } ?? []
        draftAsDictated = nil
        let submittedAttachments = attachments
        // A slash command leaves the reply attached for the next message.
        let submittedReply = ComposerReplyReference.appliesToDraft(
            trimmed,
            hasAttachments: !submittedAttachments.isEmpty
        ) ? replyReference : nil
        let repliedText = ComposerReplyReference.outboundText(
            trimmed,
            hasAttachments: !submittedAttachments.isEmpty,
            replyingTo: submittedReply
        )
        // A side agent takes the message, quote and all, as its command.
        let outboundText = choice?.slashCommand.map { "/\($0) \(repliedText)" } ?? repliedText
        let submittedAction = choice.map { $0.busyInputMode?.composerAction ?? .send } ?? action
        let submittedDraftKey = loadedDraftKey ?? activeDraftKey
        let submittedClearCount = draftStore.clearCount(for: submittedDraftKey.dashboard)
        // A far chat's draft is its own dashboard's, not the screen's.
        let submittedDashboardID = submittedDraftKey.dashboard ?? chat.activeDashboardID
        let submittedChatTitle = chat.displayedChatTitle
        // The words may come back after the chat's runtime id has moved on:
        // they go back by its durable id, as a waiting message's do.
        let submittedRestoreKey = submittedDraftKey == activeDraftKey
            ? chat.durableComposerDraftKeyOnScreen : submittedDraftKey
        // Clear the chat's durable record, not a runtime id it moved past.
        let submittedDraftBucket = draftStore.submissionBucket(for: submittedDraftKey, chatID: submittedRestoreKey.sessionID)
        let submissionContext = chat.composerSubmissionContext()
        let submittedDraftContent = ComposerDraft(text: text, attachments: attachments, replyReference: replyReference)
        rotateAttachmentGeneration()
        collapseSubmittedDraft(clearingReply: submittedReply != nil, keepingFocus: wasTyping, fromFullEditor: fromFullEditor)
        // Unlike submittedDraftContent, capture what the collapse left in the
        // field (including a reply kept for the next message), not what we sent.
        let submittedBaseline = ComposerDraft(text: text, attachments: attachments, replyReference: replyReference)
        let baselineAtCollapse = loadedDraftContent
        let collapseID = collapsedSubmission.begin()

        switch submittedAction {
        case .send: Haptics.medium()
        case .steer, .queue: Haptics.light()
        case .interrupt: Haptics.warning()
        case .stop, .unavailable: break
        }

        Task {
            defer { collapsedSubmission.finish(collapseID) }
            let didSubmit = await SendTrace.$sending.withValue(tap) {
                let didSubmit = await SentBubbleDeparture.$isUnderWay.withValue(true) {
                    await chat.submitComposer(
                        text: outboundText,
                        attachments: submittedAttachments,
                        context: submissionContext,
                        onBusy: nil,
                        busyMode: choice?.busyInputMode,
                        runsSlashCommands: true,
                        voiceTurn: false,
                        turnSurface: nil
                    )
                }
                SendTrace.shared.note(didSubmit ? "Left the composer" : "Didn't leave the composer (Hermes may still have it, see above)")
                return didSubmit
            }
            guard didSubmit else {
                restoreSubmittedDraftIfNeeded(
                    text: submittedText,
                    attachments: submittedAttachments,
                    replyReference: submittedReply,
                    for: submittedDraftKey,
                    restoringTo: submittedRestoreKey,
                    dashboardID: submittedDashboardID,
                    chatTitle: submittedChatTitle,
                    stoppedQuietly: chat.composerSubmissionStoppedQuietly(submissionContext),
                    clearCount: submittedClearCount
                )
                Haptics.error()
                return
            }
            // Only clear the draft these words came from (the saved words the
            // field loaded and edited, or the words sent): a newer host copy
            // applied here that the field never showed stays.
            let storedNow = draftStore.peek(submittedDraftKey)
            if ComposerBar.shouldClearSubmittedDraft(
                hasDraft: draftStore.hasDraft(for: submittedDraftKey),
                stored: storedNow,
                submitted: submittedDraftContent,
                baseline: baselineAtCollapse,
                clearCountAtSend: submittedClearCount,
                clearCountNow: draftStore.clearCount(for: submittedDraftKey.dashboard)
            ) {
                draftStore.removeDraft(for: submittedDraftBucket)
            }
            guard loadedDraftKey == submittedDraftKey else { return }
            // The field is now the emptied baseline: a lifecycle save after
            // this must not record a clear that would wipe a newer host draft
            // this send didn't clear. Capture the collapse's state (not any
            // next message typed during the await) so that new message saves,
            // but keep a baseline a lifecycle save advanced meanwhile.
            if collapsedSubmission.current == collapseID { loadedDraftContent = submittedBaseline }
            // A prefill the reply asked for (a slash command's) goes in
            // here if its update hasn't put it in yet.
            applyPendingPrefill()
            isShowingSlashSuggestions = Self.shouldShowSlashSuggestions(for: text, isProgrammaticDraftRestore: false)
        }
    }

    /// The chat on screen is still on its way: the message waits in it as
    /// "Sends when connected" and goes once the chat is ready
    /// (AppState+PendingSend.swift). Text only.
    private func queueUntilChatIsReady(_ trimmed: String) {
        // Files wait for the chat itself: Send isn't offered for them until
        // it's ready, so a tap that lands as Send goes away says so with a
        // warning, as a drop still staging does, rather than nothing (issue
        // 4716). The files stay in the composer.
        guard attachments.isEmpty, pendingScreenshot == nil else {
            SendTrace.shared.note("Held: files wait until the chat is ready")
            Haptics.warning()
            return
        }
        guard action == .send else {
            SendTrace.shared.note("Held: the chat isn't ready and Send isn't offered")
            return
        }
        let submittedReply = ComposerReplyReference.appliesToDraft(trimmed, hasAttachments: false)
            ? replyReference : nil
        let submittedDraftKey = loadedDraftKey ?? activeDraftKey
        guard chat.sendWhenConnected(trimmed, replyReference: submittedReply) else {
            SendTrace.shared.note("Held: the message couldn't wait for the chat")
            Haptics.error()
            return
        }
        SendTrace.shared.note("Waits to send once the chat is ready")
        if !dictation.isTranscribing {
            dictation.onFinish = nil
            dictation.cancel()
        }
        let fromFullEditor = isShowingFullEditor
        let wasTyping = isFocused || fromFullEditor
        isShowingFullEditor = false
        collapseSubmittedDraft(clearingReply: submittedReply != nil, keepingFocus: wasTyping, fromFullEditor: fromFullEditor)
        let queuedChatID = submittedDraftKey == activeDraftKey
            ? chat.durableComposerDraftKeyOnScreen.sessionID
            : (draftStore.owner(of: submittedDraftKey) ?? submittedDraftKey.sessionID)
        draftStore.removeDraft(for: submittedDraftKey, chatID: queuedChatID)
        Haptics.medium()
    }

    /// Words AppState puts back: a waiting message that wasn't sent, or
    /// the one its Edit took back. Into the field when they're this draft's,
    /// otherwise into their chat's stored draft.
    private func applyComposerRestoreRequests() {
        guard let loadedDraftKey else { return }
        var restoredIntoField = false
        // Which restores it takes: handlesRestoreRequest's rule.
        let draftDashboardID = loadedDraftKey.dashboard ?? chat.activeDashboardID
        for request in chat.composerRestoreRequests
        where Self.handlesRestoreRequest(request, draftDashboard: draftDashboardID, activeDashboard: chat.activeDashboardID) {
            if restoreRequest(request, belongsTo: loadedDraftKey) {
                // Only a send's own words can be the refused message: a
                // shared draft, a dictation retry or a waiting message's
                // Edit is never sent on its own.
                if request.sharedDraftID == nil, request.dictationClipID == nil, !request.focuses {
                    restoredIntoField = true
                }
                let restored = ComposerDraft(text: text, attachments: attachments, replyReference: replyReference)
                    .restoring(request.draft)
                // Put back, not typed: a "/cmd" draft opens no suggestions.
                if text != restored.text { suppressNextTextChangeSuggestions = true }
                replaceComposerText(restored.text, cursorAtEnd: true)
                attachments = restored.attachments
                replyReference = restored.replyReference
                if request.focuses {
                    // After this update, as a focus request does.
                    Task { @MainActor in
                        isFocused = true
                    }
                }
            } else {
                // A draft another chat's now goes back first, so the message
                // never joins words saved for another chat (#2794 review).
                returnDraftsToTheirOwners(near: request.key, keeping: loadedDraftKey)
                let key = draftStore.keys.first { chat.composerDraftKeysAreSameChat($0, request.key) }
                    ?? request.key
                draftStore.save(draftStore.draft(for: key).restoring(request.draft), for: key,
                                owner: chat.composerDraftOwner(for: key))
            }
            chat.consumeComposerRestoreRequest(request.id)
        }
        // A refused message can come back in the same update its takeover
        // finished in, after the ready token's change found the field empty:
        // it goes now that it's here (issue 2140).
        if restoredIntoField { resendAfterChatTakeover() }
    }

    private func restoreRequest(_ request: ComposerRestoreRequest, belongsTo key: ComposerDraftKey) -> Bool {
        guard request.key.dashboard == key.dashboard else { return false }
        return chat.composerDraftKeysAreSameChat(request.key, key)
    }

    @ViewBuilder
    private var goalPauseNotice: some View {
        if messagePausesGoal {
            GoalPauseNotice(store: appState.sessionControl) { submit(.queue) }
        }
    }

    /// Whether the typed message would go into the running turn, where
    /// Hermes pauses the chat's goal for it (GoalPauseNotice). Only the chat
    /// on screen has its goal here, as only it has the dock. Not while a
    /// dictation holds Send: its Queue would cut off the words still coming.
    private var messagePausesGoal: Bool { pausesGoal(action) }

    /// The same for a way to send picked from the menu.
    private func pausesGoal(_ choice: ComposerSendChoice) -> Bool {
        choice.busyInputMode.map { pausesGoal($0.composerAction) } ?? false
    }

    private func pausesGoal(_ action: ComposerAction) -> Bool {
        guard writesToChatOnScreen, attachments.isEmpty, !isStagingDrop, !dictationHoldsSendSlot else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return GoalPauseNotice.applies(
            to: action,
            hasText: hasText,
            isSlashCommand: AppState.parseSlashCommand(trimmed) != nil,
            speaksSessionAuthority: chat.composerFilesInterrupt
        )
    }

    /// Why a waiting message came back, until the next edit or send.
    private func composerNoticeLine(_ notice: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: chat.composerNoticeSystemImage)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(notice)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                chat.dismissComposerNotice()
            } label: {
                Image(systemName: "xmark")
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Self.dismissHitShape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Dismiss notice"))
            .accessibilityValue(Text(notice))
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 2)
        .accessibilityIdentifier("composer.notice")
    }

    /// A saved live call: pick it up with a new live call that continues
    /// the same row, as the voice button there does too.
    private func resumeVoiceCallButton(_ callID: String) -> some View {
        Button {
            dismissComposer()
            Haptics.selection()
            Task { await appState.resumeVoiceCall(sessionID: callID) }
        } label: {
            Group {
                if appState.isPreparingVoiceResume {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "phone.arrow.up.right")
                }
            }
            .scaledFont(.subheadline.weight(.semibold))
            .foregroundStyle(Color.conduitAccent)
            .frame(width: Self.controlSize, height: Self.controlSize)
            .conduitGlassControl(cornerRadius: Self.controlSize / 2, tint: .conduitAura.opacity(0.14), interactive: false)
            .padding(Self.controlHitPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(appState.isPreparingVoiceResume || appState.voiceWaitsForRunningTurn)
        .accessibilityShowsLargeContentViewer {
            Label(AppLocalization.string("Resume call"), systemImage: "phone.arrow.up.right")
        }
        .accessibilityLabel(AppLocalization.string("Resume call"))
        .accessibilityHint(AppLocalization.string("Starts a new live call that continues this one", table: .chat))
    }

    /// Opens Voice. A waveform, so it reads as "talk live", apart from the
    /// plain mic that dictates.
    private var voiceButton: some View {
        let canOpenVoice = canOpenVoiceFromComposer
        return Button {
            openVoiceFromComposer()
        } label: {
            Image(systemName: appState.canStartPhoneVoiceConversation ? "waveform" : "waveform.slash")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(canOpenVoice ? Color.accentColor : Color.secondary)
                .frame(width: Self.controlSize, height: Self.controlSize)
                .conduitGlassControl(
                    cornerRadius: Self.controlSize / 2,
                    tint: appState.canStartPhoneVoiceConversation ? .conduitAura.opacity(0.14) : .secondary.opacity(0.06),
                    interactive: false
                )
                .composerGlassID("composer-action", in: glassNamespace)
                .padding(Self.controlHitPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canOpenVoice)
        .accessibilityShowsLargeContentViewer {
            Label("Start voice conversation", systemImage: "waveform")
        }
        .accessibilityLabel(Text("Start voice conversation"))
        .accessibilityHint(appState.phoneVoiceUnavailableReason
            ?? (writesToChatOnScreen
                ? AppLocalization.string("Starts a voice call; in a chat with messages, the call works in that chat", table: .chat)
                : AppLocalization.string("Opens this chat, then starts a voice call in it", table: .chat)))
    }

    /// Tap to dictate into the draft, tap again to stop; the words are
    /// never sent on their own. Neutral glass, so the tinted voice/send
    /// slot stays the one "go" control.
    private var dictateButton: some View {
        let canDictate = canDictateFromComposer
        let looksAvailable = dictateLooksAvailable
        let isCapturing = dictation.isCapturing
        // A Hermes dictation still transcribing pulses too, and a tap
        // waits for its words.
        let isActive = isCapturing || dictation.isStarting || dictation.isTranscribing
        return Button {
            switch ComposerDictation.tap(
                isCapturing: dictation.isCapturing,
                isStarting: dictation.isStarting,
                canDictate: canDictate,
                isTranscribing: dictation.isTranscribing
            ) {
            case .start: beginDictation()
            case .stop: dictation.stop()
            // Tapped again before the microphone came up.
            case .cancelStart: dictation.cancel()
            case .nothing: break
            }
        } label: {
            Image(systemName: isCapturing ? "mic.fill" : "mic")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isCapturing ? Color.red : (looksAvailable ? Color.primary : Color.secondary))
                // Pulses from the tap, so a start still waiting on
                // permission or the microphone shows it's in flight.
                .symbolEffect(.pulse, isActive: isActive && !reduceMotion)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: Self.controlSize, height: Self.controlSize)
                .conduitGlassControl(
                    cornerRadius: Self.controlSize / 2,
                    tint: isCapturing ? .red.opacity(0.16) : .primary.opacity(0.025),
                    interactive: false
                )
                .padding(Self.controlHitPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A tap through a short resync does nothing (`ComposerDictation.tap`).
        .disabled(!looksAvailable && !isActive)
        .accessibilityShowsLargeContentViewer {
            Label {
                dictateTitle(isCapturing: isCapturing)
            } icon: {
                Image(systemName: isCapturing ? "mic.fill" : "mic")
            }
        }
        .accessibilityLabel(dictateTitle(isCapturing: isCapturing))
        .accessibilityIdentifier("composer.dictate")
        .accessibilityHint(isCapturing
            ? AppLocalization.string("Stops dictating; the words stay in the message")
            : (dictation.isStarting || dictation.isTranscribing ? "" : (appState.isVoiceInUse
                ? AppLocalization.string("Dictation is unavailable while a voice conversation has the microphone", table: .chat)
                : AppLocalization.string("Types what you say into the message", table: .chat))))
    }

    private func dictateTitle(isCapturing: Bool) -> Text {
        if isCapturing { return Text("Stop dictation") }
        if dictation.isStarting { return Text("Cancel dictation") }
        if dictation.isTranscribing { return Text("Transcribing") }
        return Text("Dictate")
    }

    private func openVoiceFromComposer() {
        dismissComposer()
        Haptics.selection()
        // A chat beside the open one: a call runs in the chat on screen, so
        // its chat opens there first, then the call starts (Eric 2026-12-06).
        if let kept = chat as? KeptComposerChat {
            let opening = appState.openKeptChatForCall(kept.chat)
            guard opening != .refused else { return }
            if opening == .opensMainWindow { openWindow(id: "conduit-primary") }
            Task { await appState.callInKeptChatOnceOpen(kept.chat) }
            return
        }
        Task {
            _ = await appState.openVoiceConversation(
                PendingVoiceIntent(
                    profile: chat.activeProfile,
                    startsFreshConversation: false,
                    source: .composer
                )
            )
        }
    }

    private var canOpenVoiceFromComposer: Bool {
        guard appState.canStartPhoneVoiceConversation, chat.composerIsEnabled else { return false }
        if writesToChatOnScreen { return !appState.voiceWaitsForRunningTurn }
        // Its own turn, by its own profile's engine.
        return !AppState.voiceWaitsForRunningTurn(
            isBusy: chat.isBusy,
            liveEngine: appState.configuredLiveVoiceEngine(profile: chat.activeProfile)
        )
    }

    /// Dictation transcribes through the chat's own Hermes and profile
    /// (`makeDictationGateway`), a pane's too since stage 4a. It writes into
    /// the draft, so it starts whenever the field takes text, a chat still
    /// being read back included (issue 4224): the words wait in the draft
    /// as typed ones do.
    private var canDictateFromComposer: Bool {
        chat.composerTakesText && !appState.isVoiceInUse
    }

    private var dictateLooksAvailable: Bool {
        Self.dictateLooksAvailable(
            composerIsEnabled: chat.composerTakesText,
            composerWaitsForResync: chat.composerWaitsForResync,
            isVoiceInUse: appState.isVoiceInUse,
            resyncOutlastedGrace: resyncOutlastedGrace
        )
    }

    /// The dictate button keeps its look through a resync shorter than
    /// `ResyncGrace.duration`, as the round voice button does.
    static func dictateLooksAvailable(
        composerIsEnabled: Bool,
        composerWaitsForResync: Bool,
        isVoiceInUse: Bool,
        resyncOutlastedGrace: Bool
    ) -> Bool {
        ResyncGrace.looksAvailable(
            canAct: composerIsEnabled && !isVoiceInUse,
            canActOnceSynced: (composerIsEnabled || composerWaitsForResync) && !isVoiceInUse,
            outlastedGrace: resyncOutlastedGrace
        )
    }

    /// A resync shorter than `ResyncGrace.duration` in the chat the look
    /// was settled in: Send, the placeholder and the syncing line stay as
    /// they were. A resync as another chat opens shows that chat's own.
    private var resyncHoldsLook: Bool {
        chat.composerWaitsForResync && !resyncOutlastedGrace
    }

    private var heldLook: ComposerSettledLook? {
        guard resyncHoldsLook else { return nil }
        return Self.heldLook(settledLook, draftKey: chat.durableComposerDraftKeyOnScreen, holds: true)
    }

    /// The action as it looks: the held one through a short resync.
    private var lookAction: ComposerAction {
        heldLook?.action ?? action
    }

    private var currentLook: ComposerSettledLook {
        // By the chat's durable id: a reconnect can bind it a new runtime id.
        ComposerSettledLook(
            draftKey: chat.durableComposerDraftKeyOnScreen,
            action: action,
            placeholder: chat.composerPlaceholder,
            shortPlaceholder: chat.composerShortPlaceholder
        )
    }

    /// Kept only outside a resync, so it is the look from before one.
    private func keepSettledLook(_ look: ComposerSettledLook) {
        guard !chat.composerWaitsForResync else { return }
        settledLook = look
    }

    static func heldLook(_ settled: ComposerSettledLook?, draftKey: ComposerDraftKey, holds: Bool) -> ComposerSettledLook? {
        guard holds, let settled, settled.draftKey == draftKey else { return nil }
        return settled
    }

    private func beginDictation() {
        guard canDictateFromComposer else { return }
        // Reserved first: it ends a dictation still settling, whose
        // callbacks must not be the new ones.
        guard let token = dictation.reserveStart() else { return }
        dictationPrefix = text
        dictatedDraft = nil
        Haptics.medium()
        dictation.onTranscript = { transcript in
            // Typed or replaced since dictation last wrote it: the sheet
            // reports typing only on its next update, which can trail this
            // result. End the dictation instead of writing over the change.
            let prefix: String
            if ComposerDictation.draftIsAsDictationLeftIt(
                text, prefix: dictationPrefix, lastWrite: dictatedDraft
            ) {
                prefix = dictationPrefix
            } else if dictation.isTranscribing {
                // Words that never reached the draft (a Hermes upload)
                // go after whatever it holds now, sent or typed.
                prefix = text
                dictationPrefix = text
            } else {
                dictation.cancel()
                return
            }
            let draft = ComposerDictation.draft(before: prefix, dictated: transcript)
            dictatedDraft = draft
            draftAsDictated = draft
            // The cursor follows the words, so the next dictation or typing
            // carries on after them.
            replaceComposerText(draft, cursorAtEnd: true)
        }
        dictation.onFinish = { _ in
            Haptics.light()
        }
        dictation.onFailure = { message in
            composerErrorMessage = message
        }
        Task {
            do {
                try await dictation.start(token: token, hermesGateway: { chat.makeDictationGateway() })
            } catch {
                composerErrorMessage = UserFacingError.message(for: error)
            }
        }
    }

    /// Where this composer's dictations keep their recordings: none while
    /// it takes no text, so a locked composer offers nothing to retry.
    private var dictationClipIdentity: String? {
        chat.composerTakesText ? chat.makeDictationGateway()?.identity : nil
    }

    /// Retry on a dictation whose words never came: one more upload of
    /// its kept recording. The words go to the draft that was on screen
    /// when it was tapped, even if another chat opened meanwhile.
    private func retryDictationClip(_ clip: DictationClip) {
        guard let gateway = chat.makeDictationGateway(), let dashboardID = chat.activeDashboardID else {
            composerErrorMessage = AppLocalization.string("Dictation with Hermes needs a connection to Hermes.")
            return
        }
        let key = chat.durableComposerDraftKeyOnScreen
        // A sign-out of that dashboard while Hermes transcribes clears its
        // drafts: the words don't come back into it (issue 2744).
        let clearCount = draftStore.clearCount(for: key.dashboard)
        composerErrorMessage = nil
        Task {
            do {
                // With the person's corrections made, as a dictation's are (issue 4858).
                let words = try await DictationCorrections.apply(dictationClips.retry(clip, transcribe: gateway.transcribe))
                // The same rule as the send path's, tested there.
                guard let key = Self.draftKeyToKeep(loaded: key, loadedClearCount: clearCount,
                                                    storeClearCount: draftStore.clearCount(for: key.dashboard)) else { return }
                guard !words.isEmpty else {
                    composerErrorMessage = AppLocalization.string("No speech was captured.")
                    return
                }
                // A far chat's words name its own dashboard, as its draft does.
                chat.restoreRetriedDictation(words, clipID: clip.id, dashboardID: key.dashboard ?? dashboardID, key: key)
            } catch is CancellationError {
                return
            } catch is DictationClipUnreadable {
                composerErrorMessage = AppLocalization.string("The recording couldn't be read. Try again in a moment.")
            } catch {
                composerErrorMessage = AppLocalization.string("Hermes couldn't transcribe that: \(UserFacingError.message(for: error))")
            }
        }
    }

    /// Collapse the draft in the same transaction that dismisses the keyboard.
    /// Waiting for the gateway RPC leaves the side controls aligned to the old
    /// multiline field while the keyboard's safe area is already animating.
    /// `keepingFocus`: the user was typing (in the field or the full
    /// editor), which on a Mac or a hardware keyboard carries on.
    private func collapseSubmittedDraft(clearingReply: Bool, keepingFocus: Bool, fromFullEditor: Bool) {
        endInput(keepingFocus: keepingFocus, fromFullEditor: fromFullEditor)
        let updates = {
            replaceComposerText("")
            attachments = []
            if clearingReply { replyReference = nil }
            composerTextHeight = restingTextHeight
        }
        if reduceMotion {
            updates()
        } else {
            withAnimation(ConduitMotion.response) {
                updates()
            }
        }
    }

    private func restoreSubmittedDraftIfNeeded(
        text submittedText: String,
        attachments submittedAttachments: [Attachment],
        replyReference submittedReply: ComposerReplyReference?,
        for key: ComposerDraftKey,
        restoringTo durableKey: ComposerDraftKey,
        dashboardID: UUID?,
        chatTitle: String,
        stoppedQuietly: Bool,
        clearCount: UInt64
    ) {
        // A sign-out or server switch cleared the drafts while it was on
        // its way: the outgoing account's words don't come back.
        guard Self.draftKeyToKeep(loaded: key, loadedClearCount: clearCount, storeClearCount: draftStore.clearCount(for: key.dashboard)) != nil else {
            return
        }
        let failed = ComposerDraft(
            text: submittedText,
            attachments: submittedAttachments,
            replyReference: submittedReply
        )
        // AppState hands them to the composer on screen, which may not be
        // this one: leaving the chat mid-send replaces it, and words put in
        // this one's field then were lost (#1401). Words typed meanwhile
        // stay, below the message that didn't go.
        if let dashboardID {
            chat.returnFailedComposerSubmission(
                failed,
                key: durableKey,
                dashboardID: dashboardID,
                title: chatTitle,
                stoppedQuietly: stoppedQuietly
            )
            return
        }
        let restorationKey: ComposerDraftKey
        if Self.draftKeysAreEquivalent(
            key,
            activeDraftKey,
            identity: chat.activeChatScrollSessionIdentity
        ) {
            restorationKey = activeDraftKey
        } else {
            restorationKey = key
        }

        guard loadedDraftKey == restorationKey else {
            // As a restore request on a saved dashboard does: a draft another
            // chat's now goes back first, and the message is saved with its
            // chat's owner, so a runtime id Hermes hands on later can't carry
            // it into another chat (issue 2819).
            returnDraftsToTheirOwners(near: restorationKey, keeping: loadedDraftKey)
            draftStore.restoreFailedSubmission(failed, for: restorationKey,
                                               owner: chat.composerDraftOwner(for: restorationKey))
            return
        }
        let restored = ComposerDraft(text: text, attachments: attachments, replyReference: replyReference)
            .restoring(failed)
        // Put back, not typed: a failed "/cmd" opens no suggestions.
        if text != restored.text { suppressNextTextChangeSuggestions = true }
        replaceComposerText(restored.text, cursorAtEnd: true)
        attachments = restored.attachments
        replyReference = restored.replyReference
    }

    /// A screenshot chat opened with the keyboard: the field takes focus.
    private func applyFocusRequest(_ request: ComposerFocusRequest?) {
        // A locked composer keeps the request until it unlocks.
        guard let request, chat.composerIsEnabled else { return }
        chat.consumeComposerFocusRequest(request.id)
        // Left for another chat before it applied: dropped.
        guard request.sessionID == chat.activeSessionId else { return }
        // After this update: the new chat's draft load, which can land in
        // the same update, unfocuses the field.
        Task { @MainActor in
            isFocused = true
        }
    }

    /// What the composer's one mic does, keyboard up or down (Chat voice
    /// button, issue 4082). A voice message goes to the chat on screen, so
    /// a chat beside it (the beside pane, a workstream, a chat window)
    /// dictates.
    private var micAction: ChatVoiceButtonAction {
        Self.micAction(
            ChatVoiceButtonAction.resolved(profile: updates.inputs.chatVoiceButtonOverride, app: appChatVoiceButton),
            writesToChatOnScreen: writesToChatOnScreen
        )
    }

    static func micAction(_ chosen: ChatVoiceButtonAction, writesToChatOnScreen: Bool) -> ChatVoiceButtonAction {
        writesToChatOnScreen ? chosen : .dictation
    }

    /// The mic shows, unless dictation's Stop holds Send's slot, or a voice
    /// message it didn't hold (a tapped one, with its own Stop and Send)
    /// has the composer.
    private var showsMic: Bool {
        Self.showsMic(
            holdsSendSlot: dictationHoldsSendSlot,
            showsVoiceMessage: showsVoiceMessage,
            micHoldsVoiceMessage: micHoldsVoiceMessage
        )
    }

    static func showsMic(holdsSendSlot: Bool, showsVoiceMessage: Bool, micHoldsVoiceMessage: Bool) -> Bool {
        !holdsSendSlot && (!showsVoiceMessage || micHoldsVoiceMessage)
    }

    /// A voice message held on the mic, or locked from it (the mic is then
    /// its Send).
    private var micHoldsVoiceMessage: Bool {
        micAction == .voiceMessage
            && (voiceMessages.isHeld || voiceMessages.isLocked)
            && voiceMessages.sessionID == updates.inputs.activeSessionId
    }

    @ViewBuilder
    private var micButton: some View {
        if micAction == .voiceMessage {
            ComposerVoiceMessageButton(
                recorder: voiceMessages,
                canRecord: canDictateFromComposer,
                looksAvailable: dictateLooksAvailable,
                sessionID: updates.inputs.activeSessionId,
                start: { session in
                    guard ComposerVoiceMessageButton.pressStarts(pressedIn: session, open: appState.activeSessionId) else { return false }
                    await appState.startVoiceMessage()
                    return true
                },
                sendWhenStopped: { take in
                    await sendVoiceMessage { await appState.sendVoiceMessageWhenStopped(take: take, files: $0) }.value
                },
                pressChanged: voiceMessagePressChanged
            )
        } else {
            dictateButton
        }
    }

    /// Sends a voice message with the files attached here, as typed words
    /// go (issue 5631). They leave the composer with it, and come back to
    /// this chat's draft when it didn't go.
    @discardableResult
    private func sendVoiceMessage(_ send: @escaping @MainActor ([Attachment]) async -> Bool) -> Task<Void, Never> {
        let files = attachments
        let draftKey = loadedDraftKey ?? activeDraftKey
        let restoreKey = draftKey == activeDraftKey ? chat.durableComposerDraftKeyOnScreen : draftKey
        let dashboardID = draftKey.dashboard ?? chat.activeDashboardID
        let clearCount = draftStore.clearCount(for: draftKey.dashboard)
        attachments = []
        return Task {
            guard await !send(files), !files.isEmpty else { return }
            // Signed out meanwhile: the account's files don't come back.
            guard Self.draftKeyToKeep(
                loaded: draftKey, loadedClearCount: clearCount, storeClearCount: draftStore.clearCount(for: draftKey.dashboard)
            ) != nil else { return }
            // The recorder says why it didn't go, so nothing else does.
            guard let dashboardID else {
                attachments = files + attachments
                return
            }
            appState.composerRestoreRequests.append(ComposerRestoreRequest(
                dashboardID: dashboardID, key: restoreKey, draft: ComposerDraft(text: "", attachments: files, replyReference: nil),
                focuses: false, pending: nil
            ))
        }
    }

    /// A press on the voice message mic holds the layout it began in until
    /// it ends, and through the recording it locked.
    private func voiceMessagePressChanged(_ pressing: Bool) {
        if pressing {
            if voiceMessagePressRests == nil { voiceMessagePressRests = rests }
        } else if !voiceMessages.isLocked {
            voiceMessagePressRests = nil
        }
    }

    /// A quote from the transcript (#385): selected text joins the draft as
    /// a `>` quote with the cursor below it; a reply's Quote button attaches
    /// the whole reply as the "Replying to…" chip. Either way the composer
    /// takes focus for the reply.
    /// A guess from the suggestion row: sent as if typed, put in to edit,
    /// or put after the draft it continues (Predictive.swift).
    private func applyPredictiveRequest(_ request: PredictiveComposerRequest?) {
        guard let request else { return }
        chat.consumePredictiveComposerRequest(request.id)
        // Left for another chat before it applied: dropped.
        guard chat.composerIsEnabled, request.sessionID == chat.activeSessionId,
              Self.shouldApplyPrefill(
                  for: request.draftKey, loaded: loadedDraftKey,
                  identity: chat.activeChatScrollSessionIdentity
              ) else { return }
        chat.noteComposerUserEdit()
        switch request.action {
        case .insert:
            // The draft moved on since the guess was offered.
            guard text == request.draft else { return }
            replaceComposerText(Predictive.inserting(request.text, into: text), cursorAtEnd: true)
            Task { @MainActor in isFocused = true }
        case .edit:
            replaceComposerText(request.text, cursorAtEnd: true)
            Task { @MainActor in isFocused = true }
        case .send:
            // Sent in place of the draft, through the same path as Send.
            replaceComposerText(request.text, cursorAtEnd: true)
            submit()
        }
    }

    private func applyQuoteRequest(_ request: ComposerQuoteRequest?) {
        guard let request else { return }
        chat.consumeComposerQuoteRequest(request.id)
        // The composer can lock in the same update that delivers the quote
        // (the connection dropped); a locked draft takes nothing.
        guard chat.composerIsEnabled else { return }
        // Quoting is composing: a pending automatic chat resume must not
        // switch away from the draft it just changed.
        chat.noteComposerUserEdit()
        let announcement: String
        switch request.content {
        case .text(let quote):
            // A running dictation would rewrite the draft from where it began.
            dictation.yieldToTyping()
            replaceComposerText(ChatQuote.inserting(quote, into: text), cursorAtEnd: true)
            isShowingSlashSuggestions = false
            announcement = AppLocalization.string("Quoted in your message")
        case .reply(let reference):
            // Quotes add up, numbered in order (desktop issue 1672).
            let combined = replyReference.map { $0.adding(reference) } ?? reference
            withAnimation(reduceMotion ? nil : ConduitMotion.response) {
                replyReference = combined
            }
            announcement = combined.quotes.count > 1
                ? AppLocalization.string("Quote \(String(combined.quotes.count)) added")
                : AppLocalization.string("Replying to \(reference.authorName)")
        }
        Haptics.selection()
        isFocused = true
        // VoiceOver hears where the quote went, queued behind what it says
        // about the newly focused composer rather than cut off by it.
        UIAccessibility.post(
            notification: .announcement,
            argument: NSAttributedString(
                string: announcement,
                attributes: [.accessibilitySpeechQueueAnnouncement: true]
            )
        )
    }

    /// The quotes waiting to go: one as the "Replying to" chip, several as
    /// numbered chips in a row, each a tap away from its comment.
    @ViewBuilder
    private func quoteChips(_ reference: ComposerReplyReference) -> some View {
        if reference.quotes.count == 1 {
            replyReferenceChip(reference)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(reference.quotes.enumerated()), id: \.offset) { index, quote in
                        quoteChip(quote, index: index)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AppLocalization.string("Quotes"))
            .transition(.conduitSlide(edge: .bottom, reduceMotion: reduceMotion))
        }
    }

    private func quoteChip(_ quote: ComposerQuote, index: Int) -> some View {
        HStack(spacing: 4) {
            Button {
                Haptics.selection()
                editingQuote = ComposerQuoteEditTarget(index: index)
            } label: {
                HStack(spacing: 6) {
                    QuoteNumberBadge(number: index + 1)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(quote.excerpt)
                            .scaledFont(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if quote.hasComment {
                            Text(quote.comment)
                                .scaledFont(.caption2)
                                .italic()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalization.string("Quote \(String(index + 1)): \(quote.excerpt)"))
            .accessibilityHint(AppLocalization.string("Add or change its comment"))
            Button {
                Haptics.selection()
                withAnimation(reduceMotion ? nil : ConduitMotion.response) {
                    replyReference = replyReference?.removingQuote(at: index)
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 32, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalization.string("Remove quote \(String(index + 1))"))
        }
        .padding(.leading, 10)
        .frame(maxWidth: 240, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func replyReferenceChip(_ reference: ComposerReplyReference) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "quote.bubble")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(Color.conduitAccent)
                .accessibilityHidden(true)
            Button {
                Haptics.selection()
                editingQuote = ComposerQuoteEditTarget(index: 0)
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(AppLocalization.string("Replying to \(reference.authorName)"))
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(reference.excerpt)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if reference.quotes[0].hasComment {
                        Text(reference.quotes[0].comment)
                            .scaledFont(.caption2)
                            .italic()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(AppLocalization.string("Sent with your next message. Add or change its comment."))
            Spacer(minLength: 0)
            Button {
                Haptics.selection()
                withAnimation(reduceMotion ? nil : ConduitMotion.response) {
                    replyReference = nil
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .scaledFont(.body)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalization.string("Remove quoted reply"))
            .accessibilityIdentifier("composer.reply-reference.remove")
        }
        .padding(.leading, 12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .transition(.conduitSlide(edge: .bottom, reduceMotion: reduceMotion))
    }

    /// Opening a call, and a send or Stop where the field gives up focus
    /// (`endInput`), move attention back to the live conversation. The
    /// UIKit text view observes this binding and resigns first responder,
    /// which dismisses the software keyboard.
    private func dismissComposer() {
        isFocused = false
        isShowingSlashSuggestions = false
    }

    /// A send or Stop: on a Mac or with a hardware keyboard the field keeps
    /// focus for the next message, as a desktop client's does, when the
    /// user was typing; otherwise the keyboard goes (`dismissComposer`).
    private func endInput(keepingFocus wasTyping: Bool, fromFullEditor: Bool = false) {
        guard wasTyping, ComposerLayout.keepsFocusAfterSend() else {
            dismissComposer()
            return
        }
        isShowingSlashSuggestions = false
        // From the full editor, once its sheet has gone: focus asked for
        // while it's still dismissing leaves the keyboard down.
        if fromFullEditor {
            focusesAfterFullEditor = true
            return
        }
        // After this update: the send rebuilds the field (a new editor
        // identity). A chat opened meanwhile has a field of its own.
        let focusEditorIdentity = editorIdentity
        Task { @MainActor in
            guard editorIdentity == focusEditorIdentity else { return }
            isFocused = true
        }
    }

    private func composerDraftKey(for sessionID: String?) -> ComposerDraftKey {
        Self.composerDraftKey(for: sessionID, profile: chat.activeProfile, dashboard: chat.activeDashboardID)
    }

    private var asyncAttachmentContext: AsyncAttachmentContext {
        Self.photoImportContext(
            editorIdentity: editorIdentity,
            draftKey: activeDraftKey,
            attachmentGeneration: attachmentGeneration
        )
    }

    /// Whether a drop on the draft on screen is still staging its files.
    private var isStagingDrop: Bool {
        stagingDropOrigins.contains { shouldAcceptAsyncAttachmentCompletion(startedIn: $0) }
    }

    private func shouldAcceptAsyncAttachmentCompletion(startedIn origin: AsyncAttachmentContext) -> Bool {
        Self.shouldAcceptAsyncAttachmentCompletion(
            startedIn: origin,
            currentEditorIdentity: editorIdentity,
            currentDraftKey: activeDraftKey,
            currentAttachmentGeneration: attachmentGeneration,
            sameChat: { chat.composerDraftKeysAreSameChat($0, $1) }
        )
    }

    private func shouldAcceptPhotoPickerCompletion(openedIn origin: AsyncAttachmentContext?) -> Bool {
        Self.shouldAcceptPhotoPickerCompletion(
            openedIn: origin,
            currentEditorIdentity: editorIdentity,
            currentDraftKey: activeDraftKey,
            currentAttachmentGeneration: attachmentGeneration,
            sameChat: { chat.composerDraftKeysAreSameChat($0, $1) }
        )
    }

    static var cameraAccessMessage: String {
        AppLocalization.string("Taking a photo or video needs camera access. You can allow it in Settings.", table: .chat)
    }

    /// Asks for camera access first when it hasn't been decided, so a "Don't
    /// Allow" never leaves the picker open on a black screen; when access is
    /// off, the composer says so with a way to Settings instead.
    private func openCamera() {
        composerErrorMessage = nil
        let origin = asyncAttachmentContext
        let present = {
            cameraImportContext = origin
            showCamera = true
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            present()
        case .notDetermined:
            Task {
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                guard shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else { return }
                if granted { present() } else { showCameraAccessNotice() }
            }
        default:
            showCameraAccessNotice()
        }
    }

    private func showCameraAccessNotice() {
        composerErrorMessage = Self.cameraAccessMessage
        Haptics.error()
    }

    private func openPhotoLibraryPicker() {
        // A fresh selection each time, so items an earlier import is still
        // staging aren't picked up again.
        photoItems = []
        photoImportContext = asyncAttachmentContext
        photoImportGeneration &+= 1
        showAttachmentMenu = true
    }

    nonisolated private static func syncedContentEqual(_ lhs: ComposerDraft, _ rhs: ComposerDraft) -> Bool {
        lhs.text == rhs.text && SharedChatSync.quoteRecords(from: lhs) == SharedChatSync.quoteRecords(from: rhs)
    }

    private func sameSyncedContent(_ lhs: ComposerDraft, _ rhs: ComposerDraft) -> Bool {
        Self.syncedContentEqual(lhs, rhs)
    }

    /// A send clears the stored draft when the store still holds the words it
    /// sent or the saved words the field loaded and edited from; a newer host
    /// copy the field never showed differs from both and stays.
    nonisolated static func clearsSubmittedDraft(
        stored: ComposerDraft,
        submitted: ComposerDraft,
        baseline: ComposerDraft?
    ) -> Bool {
        if syncedContentEqual(stored, submitted) { return true }
        if let baseline, syncedContentEqual(stored, baseline) { return true }
        return false
    }

    /// Whether a successful send clears the stored draft: only while the
    /// dashboard's drafts weren't cleared meanwhile (a sign-out or server
    /// switch during the await: same `clearCount`) and the store still holds
    /// the words sent or the saved baseline (`clearsSubmittedDraft`).
    nonisolated static func shouldClearSubmittedDraft(
        hasDraft: Bool,
        stored: ComposerDraft,
        submitted: ComposerDraft,
        baseline: ComposerDraft?,
        clearCountAtSend: UInt64,
        clearCountNow: UInt64
    ) -> Bool {
        guard clearCountNow == clearCountAtSend else { return false }
        return !hasDraft || clearsSubmittedDraft(stored: stored, submitted: submitted, baseline: baseline)
    }

    /// Only the most recent collapse can own this field. Saving new words
    /// ends that ownership even if a later save restores the same text.
    struct CollapsedSubmission {
        private(set) var current: UUID?

        mutating func begin() -> UUID {
            let id = UUID()
            current = id
            return id
        }

        mutating func finish(_ id: UUID) {
            if current == id { reset() }
        }

        mutating func reset() { current = nil }

        func isRetyped(_ draft: ComposerDraft) -> Bool {
            current != nil && !draft.text.isEmpty
        }

        mutating func defersEmptySave(_ draft: ComposerDraft) -> Bool {
            if !draft.isEmpty { reset() }
            return current != nil
        }
    }

    /// What a same-chat handoff did to the store, for the field to show.
    enum SameChatDraftHandoff: Equatable {
        /// The store's draft under the destination key now: the words and
        /// locally staged files moved there, timestamp kept, destination
        /// owner taken.
        case kept(ComposerDraft)
        /// The store held no words and the field has some: save the field
        /// under the destination key.
        case saveField
        /// The store held no words and the field is empty (a remote clear):
        /// nothing is put back; the field's baseline stays what it loaded.
        case staysCleared(ComposerDraft)
        /// The field's shared words changed since loading: save them under
        /// the destination key and drop the old key's draft.
        case resaveAndDiscard
    }

    /// The store side of a same-chat handoff (`handoffComposer(to:)` when the
    /// destination is the same chat under another id): unchanged shared words
    /// move to the destination key keeping their timestamp, take the
    /// destination's owner and carry any locally staged files; a store that no
    /// longer holds the words (a remote clear) doesn't get them put back.
    @MainActor
    static func handOffSameChatDraft(
        store: ComposerDraftStore,
        loadedKey: ComposerDraftKey,
        destinationKey: ComposerDraftKey,
        owner: String?,
        field: ComposerDraft,
        loaded: ComposerDraft?
    ) -> SameChatDraftHandoff {
        guard let loaded, syncedContentEqual(loaded, field) else { return .resaveAndDiscard }
        guard store.hasDraft(for: loadedKey) else {
            return field.isEmpty ? .staysCleared(loaded) : .saveField
        }
        store.migrateDraft(from: loadedKey, to: destinationKey)
        if store.peek(destinationKey).attachments != field.attachments {
            store.updateAttachments(field.attachments, for: destinationKey)
        }
        store.updateOwner(owner, for: destinationKey)
        return .kept(store.peek(destinationKey))
    }

    private func saveDraft(for key: ComposerDraftKey) {
        let draft = ComposerDraft(text: text, attachments: attachments, replyReference: replyReference)
        // A direct send collapsed the field and is waiting on its result: a
        // lifecycle save of that still-empty field must not publish a clear
        // before the send lands. Words saved here since belong to the person
        // (an empty save then is their delete), so only the collapsed field waits.
        // Retyping the submitted words is a new edit too. Give it its own
        // store generation instead of skipping the save as unchanged.
        let retyped = collapsedSubmission.isRetyped(draft)
        if collapsedSubmission.defersEmptySave(draft) { return }
        let owner = loadedDraftOwner ?? chat.composerDraftOwner(for: key)
        if !retyped, key == loadedDraftKey, let loaded = loadedDraftContent, sameSyncedContent(loaded, draft) {
            // The shared words haven't changed since loading: leave a newer
            // host copy (or clear) alone. A local attachment change updates
            // only the kept attachments without restamping stale words, and
            // only a newly learned owner is recorded.
            if draftStore.hasDraft(for: key) {
                // Compare with what the store keeps (which may already include
                // an earlier attachment-only save) so reverting a staged file
                // removes it here too.
                if draft.attachments != draftStore.peek(key).attachments {
                    draftStore.updateAttachments(draft.attachments, for: key)
                    // The baseline's local files are what the store now keeps;
                    // shared words and timestamp stay those it already had.
                    if let loaded = loadedDraftContent {
                        loadedDraftContent = ComposerDraft(text: loaded.text, attachments: draft.attachments, replyReference: loaded.replyReference)
                    }
                }
                if !draft.isEmpty, draftStore.owner(of: key) != owner {
                    draftStore.updateOwner(owner, for: key)
                }
                return
            }
            // No stored draft: either it was evicted while the field stayed
            // open (keep what the field holds) or a remote clear emptied the
            // words and this field staged new files (saves files-only below).
            if draft.isEmpty { return }
        }
        // Kept with the durable id of its chat, while the list names one: a
        // runtime id Hermes later hands to another chat doesn't take the
        // words with it (issue 2782).
        draftStore.save(draft, for: key, owner: owner)
        if key == loadedDraftKey { loadedDraftContent = draft }
    }

    /// Drafts of this profile saved for a chat whose key's runtime id
    /// Hermes has since handed to another go back under their own chat's
    /// durable id (issue 2782), so no lookup below takes them for another
    /// chat's. `keeping`: the key the field holds, whose words it saves.
    private func returnDraftsToTheirOwners(near key: ComposerDraftKey, keeping kept: ComposerDraftKey? = nil) {
        for other in draftStore.keys where other != kept && other.dashboard == key.dashboard && other.profile == key.profile {
            if let owner = draftStore.owner(of: other), chat.composerDraftKey(other, isNotChatOf: owner) {
                draftStore.returnDraft(from: other, toOwner: owner)
            }
        }
    }

    /// A host sync changed stored drafts: take a newer copy (or clear) into
    /// this mounted field while it still holds what it loaded, so words don't
    /// sit visible to Send after another device cleared them. Words the
    /// person edited here stay and upload on their next save.
    private func remoteDraftStoreChanged(_ notification: Notification) {
        guard let key = loadedDraftKey,
              let dashboard = notification.userInfo?["dashboard"] as? String,
              dashboard == key.dashboard?.uuidString,
              let profile = notification.userInfo?["profile"] as? String,
              AppState.profilesMatch(profile, key.profile),
              draftStore.clearCount(for: key.dashboard) == loadedDraftClearCount else { return }
        // A host record under a reused runtime id can belong to another chat;
        // don't adopt it when this row's durable owner names a different chat.
        let rowOwner = loadedDraftOwner ?? chat.composerDraftOwner(for: key)
        if let rowOwner, !rowOwner.isEmpty, let storedOwner = draftStore.owner(of: key),
           !storedOwner.isEmpty, rowOwner != storedOwner { return }
        let field = ComposerDraft(text: text, attachments: attachments, replyReference: replyReference)
        // Local attachment changes don't block adopting the store's shared
        // words/clear; only edited words or quotes keep the field.
        guard let loaded = loadedDraftContent, sameSyncedContent(loaded, field) else { return }
        let draft = draftStore.peek(key)
        guard !sameSyncedContent(draft, loaded) else { return }
        if text != draft.text { suppressNextTextChangeSuggestions = true }
        replaceComposerText(draft.text)
        replyReference = draft.replyReference
        // Take the store's attachments only if the field hasn't staged its
        // own change since loading; the baseline becomes what the store keeps.
        if attachments == loaded.attachments { attachments = draft.attachments }
        collapsedSubmission.reset()
        loadedDraftContent = draft
        loadedDraftOwner = draftStore.owner(of: key) ?? chat.composerDraftOwner(for: key)
    }

    private func loadDraft(for key: ComposerDraftKey) {
        collapsedSubmission.reset()
        // Saved for another chat under the id this one opens by (Hermes
        // handed the runtime id on), or under one a lookup below could take
        // for this chat's: it goes back under its own chat's durable id
        // first, and this chat starts without it (issue 2782, #2794 review).
        returnDraftsToTheirOwners(near: key)
        // Kept under another of the chat's ids (typed over its saved copy,
        // or in the New Chat that created it): it's this chat's draft.
        if !draftStore.hasDraft(for: key),
           let other = draftStore.keys.first(where: { $0 != key && chat.composerDraftKeysAreSameChat($0, key) }) {
            draftStore.migrateDraft(from: other, to: key)
        }
        // Saved for this chat under a runtime id no row lists any more:
        // the owner it was saved for says it's this chat's (#2794 review).
        if !draftStore.hasDraft(for: key), let owner = chat.composerDraftOwner(for: key),
           let stranded = draftStore.keys.first(where: {
               $0 != key && $0.dashboard == key.dashboard && $0.profile == key.profile
                   && !$0.isNewConversation && draftStore.owner(of: $0) == owner
           }) {
            draftStore.migrateDraft(from: stranded, to: key)
        }
        let rowOwner = chat.composerDraftOwner(for: key)
        let storedOwner = draftStore.owner(of: key)
        let slotBelongsToOtherChat = rowOwner.map { !$0.isEmpty } == true
            && storedOwner.map { !$0.isEmpty } == true && rowOwner != storedOwner
        let draft = slotBelongsToOtherChat ? ComposerDraft.empty : draftStore.draft(for: key)
        if text != draft.text {
            suppressNextTextChangeSuggestions = true
        }
        replaceComposerText(draft.text)
        attachments = draft.attachments
        replyReference = draft.replyReference
        loadedDraftKey = key
        loadedDraftContent = draft
        loadedDraftOwner = slotBelongsToOtherChat ? rowOwner : (storedOwner ?? rowOwner)
        loadedDraftClearCount = draftStore.clearCount(for: key.dashboard)
        composerTextHeight = restingTextHeight
        isFocused = false
        isShowingSlashSuggestions = false
    }

    private func handoffComposer(to destinationKey: ComposerDraftKey) {
        guard loadedDraftKey != destinationKey else { return }
        // A sign-out or server switch cleared the store on the way here:
        // the field's draft isn't put back, and the destination's loads.
        let keptKey = Self.draftKeyToKeep(
            loaded: loadedDraftKey,
            loadedClearCount: loadedDraftClearCount,
            storeClearCount: draftStore.clearCount(for: loadedDraftKey?.dashboard)
        )
        // The same chat under another id (a saved copy's chat opening, the
        // chat a New Chat created): the field stays as it is, focus and
        // dictation with it.
        if let loadedDraftKey = keptKey, chat.composerDraftKeysAreSameChat(loadedDraftKey, destinationKey) {
            // The chat the words go on in owns them from here: a fresh chat
            // replacing a lost one is another stored id (#2794 review).
            // Unknown until its row is listed: each save resolves it then.
            loadedDraftOwner = destinationKey.isNewConversation ? nil : chat.composerDraftOwner(for: destinationKey)
            let field = ComposerDraft(text: text, attachments: attachments, replyReference: replyReference)
            // Unchanged shared words under the chat's other id keep the
            // draft's time instead of stamping an edit that didn't happen;
            // only locally staged attachment changes move with them. If the
            // store no longer has the words (a remote clear), they aren't
            // recreated (`handOffSameChatDraft`).
            switch Self.handOffSameChatDraft(
                store: draftStore,
                loadedKey: loadedDraftKey,
                destinationKey: destinationKey,
                owner: loadedDraftOwner,
                field: field,
                loaded: loadedDraftContent
            ) {
            case .kept(let kept):
                if !Self.syncedContentEqual(kept, field) {
                    if text != kept.text { suppressNextTextChangeSuggestions = true }
                    replaceComposerText(kept.text)
                    replyReference = kept.replyReference
                }
                self.loadedDraftContent = kept
            case .saveField:
                saveDraft(for: destinationKey)
                self.loadedDraftContent = field
            case .staysCleared(let loaded):
                self.loadedDraftContent = loaded
            case .resaveAndDiscard:
                saveDraft(for: destinationKey)
                draftStore.discardDraft(for: loadedDraftKey)
                self.loadedDraftContent = field
            }
            collapsedSubmission.reset()
            self.loadedDraftKey = destinationKey
            applyPendingPrefill()
            return
        }
        // Dictated words belong to the draft they started in, the full
        // editor to the chat it was opened in, and a pending transcript
        // paste to the chat it was asked in.
        dictation.cancel()
        ReturnKeyTextView.cancelPendingPaste()
        isShowingFullEditor = false
        // A quote's comment sheet edits a quote of the chat it opened in.
        editingQuote = nil
        // A send from the sheet kept focus for the chat it was in, not the
        // one loading now.
        focusesAfterFullEditor = false
        // What dictation wrote here, and the corrections it offered, are
        // this chat's draft: they aren't read against the next one.
        draftAsDictated = nil
        correctionOffer = []
        if let loadedDraftKey = keptKey {
            saveDraft(for: loadedDraftKey)
            if Self.draftKeysAreEquivalent(
                loadedDraftKey,
                destinationKey,
                identity: chat.activeChatScrollSessionIdentity
            ) {
                draftStore.migrateDraft(from: loadedDraftKey, to: destinationKey)
            }
        }
        composerErrorMessage = nil
        isFocused = false
        isShowingSlashSuggestions = false
        rotateAttachmentGeneration()
        editorIdentity = UUID()
        loadDraft(for: destinationKey)
        composerTextHeight = restingTextHeight
        isFocused = false
        // A prefill for this chat goes in over its draft; one for a chat
        // left behind is dropped.
        if let target = chat.composerPrefillDraftKey,
           !Self.draftKeysAreEquivalent(target, destinationKey, identity: chat.activeChatScrollSessionIdentity) {
            chat.consumeComposerPrefill(chat.composerPrefillToken)
        } else {
            applyPendingPrefill()
        }
        focusOnOpen()
    }

    /// On a Mac a chat opens ready to type, as in a desktop client (issue
    /// 1692): its field takes focus, at once or, while the chat can't take
    /// text yet (a sync, a chat still being made), once it can, unless
    /// another field took focus meanwhile (ReturnKeyTextView's wish). Only
    /// the composer on screen, and not over a sheet or a text field that
    /// has focus, such as the list's search.
    private func focusOnOpen() {
        // The chat on screen's field takes it, not one beside it.
        guard writesToChatOnScreen, ComposerLayout.focusesOnOpen(), returnKeysReachChat else { return }
        // After this update: the draft load unfocuses the field.
        Task { @MainActor in
            guard returnKeysReachChat, ComposerLayout.openMayTakeFocus else { return }
            isFocused = true
        }
    }

    /// ⌘V in this chat's transcript (issue 1692): the field takes focus and
    /// the paste. Only the chat on screen's, and only while it takes text.
    private func pasteFromTranscript(_ target: ComposerPasteTarget) {
        guard target == .chat, returnKeysReachChat, !updates.inputs.hasRoomSurface,
              chat.composerIsEnabled, updates.inputs.takesText else { return }
        isFocused = true
        ReturnKeyTextView.pasteOnceFocused()
    }

    /// Puts a waiting prefill in once its chat's draft is the one loaded.
    /// Opening a chat with a prefill (Try a test call, Have Hermes watch
    /// for this) changes the chat and the prefill in one update, and that
    /// chat's draft load can run after the prefill: put in first, it was
    /// saved into the chat being left and the new chat opened blank.
    private func applyPendingPrefill() {
        guard Self.shouldApplyPrefill(
            for: chat.composerPrefillDraftKey,
            loaded: loadedDraftKey,
            identity: chat.activeChatScrollSessionIdentity
        ) else { return }
        chat.consumeComposerPrefill(chat.composerPrefillToken)
        replaceComposerText(chat.composerPrefillText)
        isFocused = !text.isEmpty
        isShowingSlashSuggestions = Self.shouldShowSlashSuggestions(for: text, isProgrammaticDraftRestore: false)
    }

    private func rotateAttachmentGeneration() {
        attachmentGeneration &+= 1
        photoImportGeneration &+= 1
        photoItems = []
        photoImportContext = nil
        documentImportContext = nil
        cameraImportContext = nil
        editorIdentity = UUID()
    }

    private func handlePastedImage(_ pastedImage: PastedImage, editorIdentity callbackEditorIdentity: UUID) {
        guard callbackEditorIdentity == editorIdentity, takesAttachments else { return }
        composerErrorMessage = nil
        let metadata = Self.pastedImageAttachmentMetadata(
            for: pastedImage.typeIdentifier
        )
        addAttachment(
            data: pastedImage.data,
            name: metadata.name,
            mimeType: metadata.mimeType,
            kind: .image
        )
    }

    /// A paste past `PastedText.characterThreshold` goes in as a text
    /// attachment. Where the composer can't take files it stays in the
    /// field as before (`PastedText.chatComposerTakesPaste`), unless the
    /// field can't hold it: that one goes as a file even while the chat is
    /// read back, or is left out with a notice. Its file is written before
    /// this answers (a few milliseconds for a megabyte), so Send never goes
    /// without it and a failed write costs neither words nor selection.
    private func attachLongPaste(_ pasted: String, fitsField: Bool) -> LongPasteOutcome {
        let limitMegabytes = attachmentLimitMegabytes
        switch PastedText.destination(
            of: pasted,
            fitsField: fitsField,
            takesFiles: takesAttachments,
            attachesPastes: PastedText.chatComposerTakesPaste(
                enabled: chat.composerIsEnabled,
                waitsForChat: chat.composerWaitsForChat
            ),
            limitMegabytes: limitMegabytes
        ) {
        case .attachment:
            break
        case .field:
            return .field
        case .overAttachmentLimit:
            reportImportProblems(oversized: [PastedText.displayName], failed: [], limitMegabytes: limitMegabytes)
            return .refused
        case .noFiles:
            composerErrorMessage = PastedText.noFilesMessage
            Haptics.error()
            return .refused
        }
        guard case .staged(let attachment) = PastedText.stage(pasted, limitMegabytes: limitMegabytes) else {
            // The file couldn't be written: the words go in the field after
            // all, so the paste isn't lost, or stay on the clipboard.
            if fitsField { return .field }
            reportImportProblems(oversized: [], failed: [PastedText.displayName], limitMegabytes: limitMegabytes)
            return .refused
        }
        composerErrorMessage = nil
        attachments.append(attachment)
        Haptics.light()
        return .attached
    }

    /// The sheet behind a pasted text's chip: edits replace its file, and
    /// Paste as text moves it into the field, after what was typed. Clearing
    /// all its text removes it, as × does.
    private func pastedTextActions(for id: String) -> PastedTextActions {
        PastedTextActions(
            save: { edited in
                guard let old = attachments.first(where: { $0.id == id }) else { return }
                guard !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    attachments.removeAll { $0.id == id }
                    Self.discardStagedFile(old)
                    return
                }
                let limitMegabytes = attachmentLimitMegabytes
                guard PastedText.fits(edited, limitMegabytes: limitMegabytes) else {
                    reportImportProblems(oversized: [PastedText.displayName], failed: [], limitMegabytes: limitMegabytes)
                    return
                }
                Task {
                    let outcome = await Task.detached(priority: .userInitiated) {
                        PastedText.restage(old, with: edited, limitMegabytes: limitMegabytes)
                    }.value
                    switch outcome {
                    case .staged(let updated):
                        // Removed or sent meanwhile: the edit has nothing
                        // left to replace.
                        guard let index = attachments.firstIndex(where: { $0.id == id && $0.uri == old.uri }) else {
                            Self.discardStagedFile(updated)
                            return
                        }
                        attachments[index] = updated
                        Self.discardStagedFile(old)
                    case .tooLarge(let name):
                        reportImportProblems(oversized: [name], failed: [], limitMegabytes: limitMegabytes)
                    case .failed(let name):
                        reportImportProblems(oversized: [], failed: [name], limitMegabytes: limitMegabytes)
                    }
                }
            },
            insertAsText: { pasted in
                guard let attachment = attachments.first(where: { $0.id == id }) else { return }
                attachments.removeAll { $0.id == id }
                Self.discardStagedFile(attachment)
                replaceComposerText(PastedText.joined(text, with: pasted), cursorAtEnd: true)
            }
        )
    }

    private func handlePastedImageError(_ message: String, editorIdentity callbackEditorIdentity: UUID) {
        guard callbackEditorIdentity == editorIdentity else { return }
        composerErrorMessage = Self.pastedImageErrorMessage(message)
        Haptics.error()
    }

    /// Photos and videos picked together, numbered in the order they were
    /// tapped (#334).
    static let photoPickerSelectionLimit = 10

    private func handlePhotoSelection() {
        let items = photoItems
        guard !items.isEmpty else { return }
        guard let origin = photoImportContext else {
            photoItems = []
            return
        }
        let completionGeneration = photoImportGeneration
        let limitMegabytes = attachmentLimitMegabytes
        Task {
            var tally = ImportTally()
            for (index, item) in items.enumerated() {
                guard shouldAcceptPhotoPickerCompletion(openedIn: origin) else { break }
                // File copies and JPEG re-encodes stay off the main actor;
                // only the strip update comes back here.
                let outcome = await Task.detached(priority: .userInitiated) {
                    await Self.stagePickedItem(item, ordinal: index + 1, limitMegabytes: limitMegabytes)
                }.value
                guard shouldAcceptPhotoPickerCompletion(openedIn: origin) else {
                    if case .staged(let attachment) = outcome { Self.discardStagedFile(attachment) }
                    break
                }
                record(outcome, in: &tally)
            }
            if shouldAcceptPhotoPickerCompletion(openedIn: origin) {
                finishImport(tally, limitMegabytes: limitMegabytes)
            }
            clearPhotoImportContextIfCurrent(
                completingGeneration: completionGeneration,
                completingContext: origin
            )
        }
    }

    typealias StagedImport = AttachmentStaging.StagedImport

    struct ImportTally {
        var stagedAny = false
        var oversized: [String] = []
        var failed: [String] = []
        var folders: [String]?
    }

    private func record(_ outcome: StagedImport, in tally: inout ImportTally) {
        switch outcome {
        case .staged(let attachment):
            attachments.append(attachment)
            tally.stagedAny = true
        case .tooLarge(let name):
            tally.oversized.append(name)
        case .failed(let name):
            tally.failed.append(name)
        }
    }

    /// One cue per selection: the error haptic and message when anything
    /// was left out, otherwise a light tap if something was staged.
    private func finishImport(_ tally: ImportTally, limitMegabytes: Int) {
        if tally.oversized.isEmpty && tally.failed.isEmpty && tally.folders == nil {
            if tally.stagedAny { Haptics.light() }
            return
        }
        reportImportProblems(
            oversized: tally.oversized,
            failed: tally.failed,
            folders: tally.folders,
            limitMegabytes: limitMegabytes
        )
    }

    /// Copies one picked item into the staging folder under its real name
    /// and type. Videos stay files end to end; images in a format model
    /// providers can't read (HEIC...) are re-encoded as JPEG.
    nonisolated static func stagePickedItem(_ item: PhotosPickerItem, ordinal: Int, limitMegabytes: Int) async -> StagedImport {
        let pickedType = item.supportedContentTypes.first
        let fallbackName = AttachmentTypePolicy.filename(suggested: nil, type: pickedType, ordinal: ordinal)
        if let file = try? await item.loadTransferable(type: PickedMediaFile.self) {
            let type = UTType(filenameExtension: file.url.pathExtension) ?? pickedType
            let name = AttachmentTypePolicy.filename(suggested: file.originalName, type: type, ordinal: ordinal)
            return AttachmentStaging.finishStaging(fileAt: file.url, name: name, type: type, limitMegabytes: limitMegabytes)
        }
        // Some images only hand over their bytes. Videos never take this
        // path: it would hold the whole file in memory.
        guard pickedType?.conforms(to: .image) == true,
              let data = try? await item.loadTransferable(type: Data.self), !data.isEmpty else {
            return .failed(fallbackName)
        }
        do {
            let url = try AttachmentStaging.destination(for: fallbackName)
            try data.write(to: url, options: .atomic)
            return AttachmentStaging.finishStaging(fileAt: url, name: fallbackName, type: pickedType, limitMegabytes: limitMegabytes)
        } catch {
            return .failed(fallbackName)
        }
    }

    nonisolated static func discardStagedFile(_ attachment: Attachment) {
        guard let url = URL(string: attachment.uri), url.isFileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func reportImportProblems(oversized: [String], failed: [String], folders: [String]? = nil, limitMegabytes: Int) {
        var messages: [String] = []
        if !oversized.isEmpty {
            messages.append(AttachmentSizeLimit.tooLargeMessage(names: oversized, megabytes: limitMegabytes))
        }
        if !failed.isEmpty {
            let list = failed.joined(separator: ", ")
            messages.append(AppLocalization.string("Could not prepare \(list) for upload."))
        }
        if let folders {
            messages.append(AttachmentDrop.folderMessage(names: folders))
        }
        guard !messages.isEmpty else { return }
        composerErrorMessage = messages.joined(separator: "\n")
        Haptics.error()
    }

    private func clearPhotoImportContextIfCurrent(
        completingGeneration: UInt64,
        completingContext: AsyncAttachmentContext
    ) {
        guard Self.shouldClearPhotoImportContext(
            completingGeneration: completingGeneration,
            completingContext: completingContext,
            currentGeneration: photoImportGeneration,
            currentContext: photoImportContext
        ) else { return }
        photoItems = []
        photoImportContext = nil
    }

    private func handleDocumentSelection(
        _ result: Result<[URL], Error>,
        startedIn origin: AsyncAttachmentContext?
    ) {
        guard let origin,
              shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else { return }
        let urls: [URL]
        switch result {
        case .success(let picked):
            urls = picked
        case .failure(let error):
            composerErrorMessage = AppLocalization.string("Could not open the file: \(UserFacingError.message(for: error))")
            Haptics.error()
            return
        }
        let limitMegabytes = attachmentLimitMegabytes
        Task {
            var tally = ImportTally()
            for url in urls {
                guard shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else { break }
                // Copied, checked and (for images) re-encoded off the main
                // actor, like picked photos.
                let outcome = await Task.detached(priority: .userInitiated) {
                    Self.stageDocument(at: url, limitMegabytes: limitMegabytes)
                }.value
                guard shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else {
                    if case .staged(let attachment) = outcome { Self.discardStagedFile(attachment) }
                    break
                }
                record(outcome, in: &tally)
            }
            if shouldAcceptAsyncAttachmentCompletion(startedIn: origin) {
                finishImport(tally, limitMegabytes: limitMegabytes)
            }
        }
    }

    /// Files dropped on the chat or its text field (#1408), staged one by
    /// one like picked documents. A composer locked for anything but a
    /// read back takes none, as its Attach menu is off then. A folder
    /// isn't attached; the notice names it and says to drop the files
    /// inside.
    private func handleDroppedFiles(_ dropped: [NSItemProvider]) {
        guard takesAttachments, !dropped.isEmpty else { return }
        composerErrorMessage = nil
        let origin = asyncAttachmentContext
        // Dragged from the Folder: their paths go in the draft (issue 1438).
        let entries = dropped.filter(WorkspaceDrag.isEntry)
        if !entries.isEmpty {
            Task {
                let reference = WorkspaceDrag.reference(to: await WorkspaceDrag.paths(from: entries))
                guard shouldAcceptAsyncAttachmentCompletion(startedIn: origin), !reference.isEmpty else { return }
                replaceComposerText(WorkspaceDrag.appending(reference, to: text), cursorAtEnd: true)
                isFocused = true
            }
        }
        let providers = dropped.filter { !WorkspaceDrag.isEntry($0) }
        guard !providers.isEmpty else { return }
        let limitMegabytes = attachmentLimitMegabytes
        let files = providers.filter { !AttachmentDrop.isFolder($0) }
        // The cursor goes in the field, so typing goes with the files, as a
        // Folder row's path does (desktop#932). Only folders: nothing attaches,
        // so the keyboard stays down; the full editor keeps its own field.
        if !files.isEmpty, !isShowingFullEditor { isFocused = true }
        let hasFolders = files.count < providers.count
        let folderNames = AttachmentDrop.folderNames(in: providers)
        if !files.isEmpty { stagingDropOrigins.append(origin) }
        Task {
            defer {
                if !files.isEmpty, let staged = stagingDropOrigins.firstIndex(of: origin) {
                    stagingDropOrigins.remove(at: staged)
                }
            }
            var tally = ImportTally()
            if hasFolders { tally.folders = folderNames }
            for (index, provider) in files.enumerated() {
                guard shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else { break }
                let outcome = await AttachmentDrop.stage(provider, ordinal: index + 1, limitMegabytes: limitMegabytes)
                guard shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else {
                    if case .staged(let attachment) = outcome { Self.discardStagedFile(attachment) }
                    break
                }
                record(outcome, in: &tally)
            }
            if shouldAcceptAsyncAttachmentCompletion(startedIn: origin) {
                finishImport(tally, limitMegabytes: limitMegabytes)
            }
        }
    }

    /// Stages a file from the document picker the same way as a picked
    /// photo: size checked before it is read, copied rather than loaded.
    nonisolated static func stageDocument(at url: URL, limitMegabytes: Int) -> StagedImport {
        let name = url.lastPathComponent
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        return AttachmentStaging.stageCopy(
            of: url,
            name: name,
            type: UTType(filenameExtension: url.pathExtension),
            limitMegabytes: limitMegabytes
        )
    }

    /// A photo from the Camera item, staged like a picked one: encoded as
    /// JPEG off the main actor, then size checked.
    private func handleCapturedPhoto(_ image: UIImage, startedIn origin: AsyncAttachmentContext?) {
        guard let origin, shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else { return }
        composerErrorMessage = nil
        let limitMegabytes = attachmentLimitMegabytes
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.stageCapturedPhoto(image, limitMegabytes: limitMegabytes)
            }.value
            guard shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else {
                if case .staged(let attachment) = outcome { Self.discardStagedFile(attachment) }
                return
            }
            var tally = ImportTally()
            record(outcome, in: &tally)
            finishImport(tally, limitMegabytes: limitMegabytes)
        }
    }

    /// A video recorded with Camera, already moved into the staging folder:
    /// staged like a picked video, compressed first when it's over the limit.
    private func handleRecordedVideo(_ recording: URL?, startedIn origin: AsyncAttachmentContext?) {
        guard let origin, shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else {
            if let recording { try? FileManager.default.removeItem(at: recording) }
            return
        }
        composerErrorMessage = nil
        let limitMegabytes = attachmentLimitMegabytes
        Task {
            let outcome: StagedImport
            if let recording {
                outcome = await Task.detached(priority: .userInitiated) {
                    await ComposerVideoCapture.stage(recordingAt: recording, limitMegabytes: limitMegabytes)
                }.value
            } else {
                outcome = .failed(AttachmentTypePolicy.filename(suggested: nil, type: .quickTimeMovie))
            }
            guard shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else {
                if case .staged(let attachment) = outcome { Self.discardStagedFile(attachment) }
                return
            }
            var tally = ImportTally()
            record(outcome, in: &tally)
            finishImport(tally, limitMegabytes: limitMegabytes)
        }
    }

    nonisolated static func stageCapturedPhoto(_ image: UIImage, limitMegabytes: Int) -> StagedImport {
        let name = AttachmentTypePolicy.jpegFilename(for: "photo")
        guard let data = image.jpegData(compressionQuality: 0.9),
              let url = try? AttachmentStaging.destination(for: name),
              (try? data.write(to: url, options: .atomic)) != nil else { return .failed(name) }
        return AttachmentStaging.finishStaging(fileAt: url, name: name, type: .jpeg, limitMegabytes: limitMegabytes)
    }

    private func clearDocumentImportContextIfCurrent(_ completingContext: AsyncAttachmentContext?) {
        guard documentImportContext == completingContext else { return }
        documentImportContext = nil
    }

    /// Pasted images: written to the staging folder off the main actor and
    /// normalized like picked photos (a pasted HEIC goes up as JPEG).
    private func addAttachment(data: Data, name: String, mimeType: String, kind: Attachment.Kind) {
        guard !data.isEmpty else { return }
        let limitMegabytes = attachmentLimitMegabytes
        guard AttachmentSizeLimit.allows(byteCount: Int64(data.count), megabytes: limitMegabytes) else {
            reportImportProblems(oversized: [name], failed: [], limitMegabytes: limitMegabytes)
            return
        }
        let origin = asyncAttachmentContext
        let type = UTType(mimeType: mimeType)
        Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> StagedImport in
                guard let url = try? AttachmentStaging.destination(for: name),
                      (try? data.write(to: url, options: .atomic)) != nil else { return .failed(name) }
                return AttachmentStaging.finishStaging(fileAt: url, name: name, type: type, limitMegabytes: limitMegabytes)
            }.value
            guard shouldAcceptAsyncAttachmentCompletion(startedIn: origin) else {
                if case .staged(let attachment) = outcome { Self.discardStagedFile(attachment) }
                return
            }
            var tally = ImportTally()
            record(outcome, in: &tally)
            finishImport(tally, limitMegabytes: limitMegabytes)
        }
    }

    private var accessibilityLabel: String {
        switch action {
        case .stop: return AppLocalization.string("Stop response", table: .chat)
        case .steer: return AppLocalization.string("Steer with message", table: .chat)
        case .interrupt: return AppLocalization.string("Interrupt and correct response", table: .chat)
        case .queue: return AppLocalization.string("Queue message", table: .chat)
        case .send: return AppLocalization.string("Send message", table: .chat)
        case .unavailable:
            return showsEmptyDraftSend ? AppLocalization.string("Send message", table: .chat) : AppLocalization.string("Composer unavailable", table: .chat)
        }
    }

    private var modelButtonTitle: String {
        let model = updates.inputs.composerModel
        return model.isEmpty ? AppLocalization.string("Model") : model
    }

    private var modelAccessibilityLabel: String {
        let model = modelButtonTitle
        // Reasoning has its own control beside the model name.
        let approvals: String
        switch approvalMode {
        case .off: approvals = AppLocalization.string(", auto-approve enabled", table: .chat)
        case .some(let mode): approvals = AppLocalization.string(", approvals: \(mode.title)", table: .chat)
        case nil: approvals = ""
        }
        let activity = chat.turnState == .running ? AppLocalization.string(", agent working", table: .chat) : ""
        return "\(model)\(approvals)\(activity)"
    }
}

// MARK: - Context Ring

struct ContextRingView: View {
    let percent: Double
    /// The chat's provider under a fifth left (orange) or limited (red): a
    /// dot on the ring (issue 3847).
    var planAlert: ProviderQuotaSummary.Alert? = nil

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ring
            if let planAlert {
                Circle()
                    .fill(planAlert.tint)
                    .frame(width: 8, height: 8)
                    .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 1.5))
                    .offset(x: 1, y: -1)
                    .accessibilityHidden(true)
            }
        }
    }

    private var ring: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.2), lineWidth: 3)
            Circle()
                .trim(from: 0, to: min(percent / 100, 1))
                .stroke(Color.conduitAccent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            // Fixed size: it sits inside the fixed 32 pt ring.
            Text("\(String(Int(percent.rounded())))%")
                .font(.system(size: 9, weight: .semibold).monospacedDigit())
        }
    }
}

// MARK: - Slash Suggestions Overlay

private struct SlashSuggestionsOverlay: View {
    let commands: [SlashCommand]
    /// The row a hardware keyboard's arrows highlighted.
    var highlighted: Int? = nil
    let onSelected: (SlashCommand) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption2) private var categoryBadgeSize: CGFloat = 9

    var body: some View {
        ScrollViewReader { reader in
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(commands.enumerated()), id: \.element.id) { index, cmd in
                    Button {
                        Haptics.selection()
                        onSelected(cmd)
                    } label: {
                        rowContent(for: cmd)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(index == highlighted ? Color.conduitAccent.opacity(0.14) : Color.clear)
                    .accessibilityAddTraits(index == highlighted ? .isSelected : [])

                    if index < commands.count - 1 {
                        Divider()
                            .opacity(0.3)
                    }
                }
            }
        }
        .onChange(of: highlighted) { _, index in
            guard let index, commands.indices.contains(index) else { return }
            reader.scrollTo(commands[index].id)
        }
        }
        .frame(maxHeight: 280)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder
    private func rowContent(for cmd: SlashCommand) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    commandName(cmd)
                    Spacer(minLength: 4)
                    categoryBadge(cmd)
                }
                if !cmd.description.isEmpty {
                    Text(cmd.description)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            HStack(spacing: 10) {
                commandName(cmd)
                    .frame(minWidth: 90, alignment: .leading)

                if !cmd.description.isEmpty {
                    Text(cmd.description)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                categoryBadge(cmd)
            }
        }
    }

    private func commandName(_ cmd: SlashCommand) -> some View {
        HStack(spacing: 0) {
            Text("/")
                .foregroundStyle(.secondary)
            Text(cmd.name)
                .foregroundStyle(.primary)
        }
        .scaledFont(.subheadline.monospaced().weight(.semibold))
    }

    @ViewBuilder
    private func categoryBadge(_ cmd: SlashCommand) -> some View {
        if let category = cmd.category, !category.isEmpty {
            Text(category)
                .font(.system(size: categoryBadgeSize, weight: .medium))
                .foregroundStyle(.conduitAccent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.conduitAccent.opacity(0.12), in: Capsule())
        }
    }
}

/// What the composer showed outside a resync, in which chat
/// (`ComposerBar.heldLook`).
struct ComposerSettledLook: Equatable {
    let draftKey: ComposerDraftKey
    let action: ComposerAction
    let placeholder: String
    let shortPlaceholder: String
}

/// Attaches `glassEffectID` directly to a composer control's inner glass
/// surface (inside the 44 pt button/menu label) so the outer `UIKitButtonHost`
/// stays hit-testable instead of being faded out by a glass morph transition
/// (issue 3933).
extension View {
    @ViewBuilder
    func composerGlassID(_ id: String, in namespace: Namespace.ID?) -> some View {
        if #available(iOS 26.0, *), let namespace {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }
}

/// The action button's glass, drawn on the 32 pt face inside the 44 pt
/// button/menu hit frame. Non-interactive so Liquid Glass never attaches
/// `_UIFlexInteractionPanGestureRecognizer` over Send's `HostingUIButton`
/// (issue 3933).
private struct ComposerActionChrome: ViewModifier {
    let tint: Color
    let action: ComposerAction

    func body(content: Content) -> some View {
        content.conduitGlassControl(
            cornerRadius: ComposerBar.controlSize / 2,
            tint: tint,
            prominent: action == .send,
            interactive: false
        )
    }
}

/// The context ring's VoiceOver label and value and its large content
/// viewer, the same for the chat on screen's button and a chat beside it's
/// read-only ring.
private struct ContextRingAccessibility: ViewModifier {
    let percent: Double
    /// The ring's dot says which provider is low and how low (issue 3847).
    let planAlertText: String?

    /// "42%", for the large content viewer.
    private var percentLabel: String { "\(Int(percent.rounded()))%" }

    func body(content: Content) -> some View {
        content
            .accessibilityShowsLargeContentViewer {
                Label(
                    AppLocalization.string("Context \(percentLabel)"),
                    systemImage: "chart.pie"
                )
            }
            .accessibilityLabel("Context usage, \(Int(percent.rounded())) percent")
            .accessibilityValue(Text(verbatim: planAlertText ?? ""))
    }
}
