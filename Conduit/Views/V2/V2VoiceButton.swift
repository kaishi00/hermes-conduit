//
//  V2VoiceButton.swift
//  Conduit
//
//  V2's voice button: a gold circle beside the tab bar on every tab and
//  project page, except split beside a chat that shows its own. A tap starts voice where the user is (a new call, or a
//  new chat in the open project's folder); touch and hold on a tab lists
//  the three most recent conversations to talk in instead. While a call is
//  minimised the button brings it back, its bars moving. Beside a chat's
//  composer it is the chat's call, whatever Chat voice button says: that
//  choice is the composer's mic (issue 4082).
//

import SwiftUI

/// Where the voice button sits, which decides what a tap starts.
enum V2VoiceContext: Equatable {
    /// Sessions, Tasks and Settings: a new call in the current profile.
    case home
    /// Bots Home: a tap lists the bots, the one used last first, and
    /// picking one calls it in its Bot Chat (Eric 2026-11-03).
    case bots
    /// A project's page: a new chat in that project's folder, in voice.
    case project(ProjectSummary)
    /// The open conversation: voice in it (a Bot Chat calls its bot, a
    /// saved call's row resumes the call).
    case conversation

    /// The same button: a project's page is told apart by its folder, all
    /// the button reads of it, so the page's other changes (its chats, its
    /// count) don't redraw the button.
    func isSameVoiceButton(as other: V2VoiceContext) -> Bool {
        switch (self, other) {
        case (.home, .home), (.bots, .bots), (.conversation, .conversation): return true
        case (.project(let mine), .project(let theirs)):
            return V2VoiceButton.folder(of: mine) == V2VoiceButton.folder(of: theirs)
        default: return false
        }
    }
}

/// The gold circle or its top-bar glyph. This outer view reads AppState, so
/// it runs with every publish, and hands what the button shows to
/// `V2VoiceButtonContent`, which redraws only when that changes: several
/// buttons stay alive under a pushed chat (the tabs', a top bar's, a
/// project page's), and none of them should redraw during a push or a
/// swipe back.
struct V2VoiceButton: View {
    /// The button's look: the gold circle, or a plain glyph in a top bar
    /// when the gold circle starts new chats instead.
    enum Style: Equatable {
        case circle
        /// In a top bar's glass capsule, like New chat's pencil.
        case capsule
        /// In a navigation bar's toolbar.
        case toolbar
    }

    let context: V2VoiceContext
    var style: Style = .circle
    /// Faded out (the expanded composer): its bars stop redrawing unseen.
    var isHidden = false
    @EnvironmentObject private var appState: AppState

    static let diameter: CGFloat = 56

    var body: some View {
        V2VoiceButtonContent(
            context: context,
            style: style,
            isHidden: isHidden,
            inputs: V2VoiceButtonInputs(appState: appState, context: context),
            appState: appState
        )
        .equatable()
    }

    /// The `limit` most recently active of `sessions`, newest first, ties
    /// in list order. One pass rather than a sort: the button reads them
    /// with every AppState publish.
    static func mostRecent(_ sessions: [SessionSummary], limit: Int) -> [SessionSummary] {
        var recent: [SessionSummary] = []
        for session in sessions {
            let activity = session.lastActivityAt ?? 0
            let index = recent.firstIndex { ($0.lastActivityAt ?? 0) < activity } ?? recent.count
            guard index < limit else { continue }
            recent.insert(session, at: index)
            if recent.count > limit { recent.removeLast() }
        }
        return recent
    }

    static func botsToCall(_ roster: [BotProfile]) -> [BotProfile] {
        let shown = roster.filter { !$0.isHiddenByMeta }
        return shown.enumerated().sorted { a, b in
            let left = a.element.lastActive ?? 0, right = b.element.lastActive ?? 0
            return left != right ? left > right : a.offset < b.offset
        }.map(\.element)
    }

    /// The bot a menu's choice names, as the roster has it now: the menu
    /// keeps only its name and label. Nil once it has left the roster.
    static func bot(_ choice: V2VoiceBotChoice, in roster: [BotProfile]) -> BotProfile? {
        roster.first { $0.name == choice.id }
    }

    /// The project's folder for a new chat, as its page reads it.
    static func folder(of project: ProjectSummary) -> String? {
        guard let path = project.primaryPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        return path
    }
}

/// A bot in Bots Home's voice menu: what the menu shows of it. The tap
/// reads the bot itself from the roster.
struct V2VoiceBotChoice: Identifiable, Equatable {
    /// The bot's profile name.
    let id: String
    let label: String
}

/// A recent conversation in the voice button's menu.
struct V2VoiceRecentChat: Identifiable, Equatable {
    let id: String
    let title: String
}

/// What a voice button shows, read from AppState once per publish. The
/// button redraws when one of these changes, and not otherwise.
struct V2VoiceButtonInputs: Equatable {
    /// A minimised call: the button is the way back to it.
    let returnsToCall: Bool
    /// Voice is off for this profile: the button opens its setup instead.
    let needsSetup: Bool
    /// A call can start here now, but for a start of this button's own
    /// still in flight.
    let canStartCall: Bool
    /// `canStartCall` once a resync the composer waits on is done: the
    /// button keeps its look through a short one.
    let canStartCallOnceSynced: Bool
    /// Why a call can't start, for VoiceOver.
    let unavailableReason: String?
    /// Home's menu: the three most recently active conversations of this
    /// profile, but Pulse's own chat, which the Pulse screen stands in for.
    let recentChats: [V2VoiceRecentChat]
    /// Bots Home's menu: the bots shown there, the one that talked last
    /// first.
    let callableBots: [V2VoiceBotChoice]
    /// The call's label in the chat, whatever the button's tap does.
    let conversationCallLabel: String
    /// The App Language its labels were made in.
    let language: AppLanguage
    /// In a chat, the chat on screen by its durable draft key: a tap held
    /// through its read back is dropped once another chat opens.
    let chatOnScreen: ComposerDraftKey?

    @MainActor
    init(appState: AppState, context: V2VoiceContext) {
        language = AppLanguage.current
        chatOnScreen = context == .conversation ? appState.durableComposerDraftKeyOnScreen : nil
        returnsToCall = appState.minimisedLiveVoice != nil
        needsSetup = !appState.showsComposerVoiceButton
        let voiceInUse = appState.isVoiceInUse
        let composerIsEnabled = appState.composerIsEnabled
        let composerEnabledOnceSynced = composerIsEnabled || appState.composerWaitsForResync
        unavailableReason = appState.phoneVoiceUnavailableReason
        // A live mode is off while Conduit reconnects, which a resync the
        // composer waits on is: once synced it is connected again.
        let blockedOnceSynced = appState.isPreparingVoiceResume || voiceInUse
            || (unavailableReason != nil
                && !(appState.composerWaitsForResync && unavailableReason == VoiceSetupIssue.notConnected.message))
        if appState.isPreparingVoiceResume || unavailableReason != nil || voiceInUse {
            canStartCall = false
        } else if context == .conversation {
            // In a chat, like the composer's voice button: not mid-sync, and a
            // running reply only holds back classic voice.
            canStartCall = composerIsEnabled && !appState.voiceWaitsForRunningTurn
        } else {
            canStartCall = true
        }
        if blockedOnceSynced {
            canStartCallOnceSynced = false
        } else if context == .conversation {
            canStartCallOnceSynced = composerEnabledOnceSynced && !appState.voiceWaitsForRunningTurn
        } else {
            canStartCallOnceSynced = true
        }
        if context == .home {
            let sessions = appState.activeProfileSessions
            let listed = appState.pulseHomeChat == nil ? sessions : sessions.filter { !appState.isPulseHomeChat($0) }
            recentChats = V2VoiceButton.mostRecent(listed, limit: 3).map { V2VoiceRecentChat(id: $0.id, title: $0.title) }
        } else {
            recentChats = []
        }
        callableBots = context == .bots
            ? V2VoiceButton.botsToCall(appState.shownBotRoster).map { V2VoiceBotChoice(id: $0.name, label: $0.displayLabel) }
            : []
        if context != .conversation {
            conversationCallLabel = ""
        } else if appState.openChatCallToResume != nil {
            conversationCallLabel = AppLocalization.string("Resume call")
        } else if appState.activeBotChatProfile != nil {
            conversationCallLabel = AppLocalization.string("Call \(appState.conversationAgentIdentity.name)", table: .voice)
        } else {
            conversationCallLabel = AppLocalization.string("Talk in this conversation", table: .voice)
        }
    }
}

/// The button itself, behind `.equatable()`: AppState is held for its
/// actions only, never observed here.
struct V2VoiceButtonContent: View, Equatable {
    let context: V2VoiceContext
    let style: V2VoiceButton.Style
    /// Faded out (the expanded composer): its bars stop redrawing unseen.
    let isHidden: Bool
    let inputs: V2VoiceButtonInputs
    let appState: AppState
    @Environment(\.v2MainButtonDiameter) private var mainButtonDiameter
    /// A start in flight: a second tap doesn't make a second chat or call.
    @State private var isStarting = false
    /// A resync has kept the button off past `ResyncGrace.heldTapLimit`:
    /// it dims.
    @State private var resyncOutlastedGrace = false
    /// A tap while the chat is read back: the call starts once it's ready.
    @State private var heldTap: ResyncHeldTap?

    nonisolated static func == (lhs: V2VoiceButtonContent, rhs: V2VoiceButtonContent) -> Bool {
        lhs.context.isSameVoiceButton(as: rhs.context) && lhs.style == rhs.style && lhs.isHidden == rhs.isHidden
            && lhs.inputs == rhs.inputs && lhs.appState === rhs.appState
    }

    private var returnsToCall: Bool { inputs.returnsToCall }
    private var needsSetup: Bool { inputs.needsSetup }

    private var canAct: Bool { canAct(canStartCall: inputs.canStartCall) }

    private func canAct(canStartCall: Bool) -> Bool {
        if returnsToCall || needsSetup { return true }
        return !isStarting && canStartCall
    }

    /// Off only until the chat has been read back.
    /// A tap is held through a read back in a chat only: at Home, Bots
    /// and a project page the button waits only on a reconnect, and a call
    /// starting by itself there would start one of its own.
    private var holdsTaps: Bool { context == .conversation }

    private var waitsForResync: Bool {
        ResyncGrace.waits(canAct: canAct, canActOnceSynced: canAct(canStartCall: inputs.canStartCallOnceSynced))
    }

    /// Looks ready, and takes the press: every return to the app reads the
    /// chat back, and a tap meanwhile is held (`heldTap`) and starts the
    /// call once it's done, up to `ResyncGrace.heldTapLimit`.
    private var looksAvailable: Bool { canAct || (waitsForResync && !resyncOutlastedGrace) }

    private var recentChats: [V2VoiceRecentChat] { inputs.recentChats }

    private var showsRecentMenu: Bool {
        context == .home && !returnsToCall && !needsSetup && !recentChats.isEmpty
    }

    /// Bots Home's button: which bot to call, never a call of its own.
    private var showsBotMenu: Bool {
        context == .bots && !returnsToCall && !needsSetup && !callableBots.isEmpty
    }

    private var callableBots: [V2VoiceBotChoice] { inputs.callableBots }

    private var conversationCallLabel: String { inputs.conversationCallLabel }

    private var label: String {
        if returnsToCall { return AppLocalization.string("Return to call", table: .voice) }
        if needsSetup { return AppLocalization.string("Set up voice", table: .voice) }
        switch context {
        case .home: return AppLocalization.string("New voice call")
        case .bots:
            return callableBots.isEmpty ? AppLocalization.string("New voice call") : AppLocalization.string("Call a bot", table: .voice)
        case .project(let project):
            return V2VoiceButton.folder(of: project) == nil
                ? AppLocalization.string("New voice call")
                : AppLocalization.string("Talk in this project", table: .voice)
        case .conversation:
            return conversationCallLabel
        }
    }

    private var hint: String? {
        if !canAct { return inputs.unavailableReason }
        if showsBotMenu { return AppLocalization.string("Lists your bots to call one", table: .voice) }
        return showsRecentMenu ? AppLocalization.string("Touch and hold for recent conversations", table: .voice) : nil
    }

    var body: some View {
        Group {
            if showsBotMenu {
                Menu {
                    ForEach(callableBots) { bot in
                        Button {
                            call(bot)
                        } label: {
                            Label {
                                Text(verbatim: bot.label)
                            } icon: {
                                Image(systemName: "waveform")
                            }
                        }
                    }
                } label: {
                    face
                }
                .menuIndicator(.hidden)
                // The one used last stays nearest the button.
                .menuOrder(.fixed)
            } else if showsRecentMenu {
                Menu {
                    Button {
                        tap()
                    } label: {
                        Label("New voice call", systemImage: "waveform")
                    }
                    Section("Recent") {
                        ForEach(recentChats) { session in
                            Button {
                                talk(in: session.id)
                            } label: {
                                Label {
                                    Text(verbatim: session.title)
                                } icon: {
                                    Image(systemName: "bubble.left")
                                }
                            }
                        }
                    }
                } label: {
                    face
                } primaryAction: {
                    tap()
                }
                .menuIndicator(.hidden)
            } else {
                Button(action: tap) { face }
                    .buttonStyle(PressableButtonStyle())
            }
        }
        .disabled(!looksAvailable)
        // Per chat: another chat opening mid-wait gets its own time.
        .task(id: [AnyHashable(waitsForResync), AnyHashable(inputs.chatOnScreen)]) {
            resyncOutlastedGrace = false
            guard waitsForResync else { return }
            // Only the chat's button holds a tap, so only it keeps its look
            // that long; elsewhere a reconnect dims it after the grace.
            try? await Task.sleep(for: holdsTaps ? ResyncGrace.heldTapLimit : ResyncGrace.duration)
            guard !Task.isCancelled else { return }
            resyncOutlastedGrace = true
            heldTap = nil
        }
        // The chat is read back: a tap held meanwhile starts the call, in
        // the chat it was tapped in. Off for another reason now (a reply
        // that holds classic voice back, voice in use), it's dropped.
        // Another chat opened meanwhile: the tap was for the chat left.
        .onChange(of: inputs.chatOnScreen) { _, chat in
            if let held = heldTap, !(chat.map { appState.composerDraftKeysAreSameChat(held.chat, $0) } ?? false) { heldTap = nil }
        }
        .onChange(of: waitsForResync) { _, waits in
            guard !waits, let held = heldTap else { return }
            heldTap = nil
            guard canAct, held.fires(
                navigation: appState.chatNavigationGeneration,
                chat: appState.durableComposerDraftKeyOnScreen,
                sameChat: { appState.composerDraftKeysAreSameChat($0, $1) }
            ) else { return }
            // Checked again as the start runs: a move between this check
            // and the start's first step drops the tap too.
            callTap(stillFor: held)
        }
        .accessibilityLabel(label)
        .accessibilityHint(hint ?? "")
        .macTooltip(label)
        .accessibilityShowsLargeContentViewer {
            Label(label, systemImage: "waveform")
        }
    }

    @ViewBuilder private var face: some View {
        switch style {
        case .circle: circleFace
        case .capsule:
            V2CapsuleIcon(systemImage: "waveform", tint: returnsToCall ? Color.conduitAccent : nil)
                .opacity(looksAvailable ? 1 : 0.55)
        case .toolbar:
            Image(systemName: "waveform")
                .foregroundStyle(returnsToCall ? Color.conduitAccent : Color.primary)
                .opacity(looksAvailable ? 1 : 0.55)
        }
    }

    private var circleFace: some View {
        // Only a minimised call moves them: any other call's screen covers
        // the button, so it doesn't redraw unseen.
        // A held tap moves them too: the call is on its way.
        V2VoiceBars(isLive: (returnsToCall || heldTap != nil) && !isHidden)
        .frame(width: mainButtonDiameter, height: mainButtonDiameter)
        .background(Color.conduitAccent, in: Circle())
        .opacity(looksAvailable ? 1 : 0.55)
        .contentShape(Circle())
    }

    // MARK: - Actions

    private func tap() {
        if canAct {
            callTap()
        } else if holdsTaps, waitsForResync, !resyncOutlastedGrace {
            let navigation = appState.chatNavigationGeneration
            let chat = appState.durableComposerDraftKeyOnScreen
            // A second tap in the same chat changes nothing; one held in a
            // chat left meanwhile, or past its limit, gives way.
            guard heldTap?.fires(navigation: navigation, chat: chat, sameChat: { appState.composerDraftKeysAreSameChat($0, $1) }) != true else { return }
            Haptics.selection()
            heldTap = ResyncHeldTap(navigation: navigation, chat: chat)
        }
    }

    /// Voice where the button is: back to a minimised call, voice setup,
    /// or a new call.
    /// `stillFor`: a held tap's start, which goes only into the chat it
    /// was tapped in.
    private func callTap(stillFor held: ResyncHeldTap? = nil) {
        guard canAct else { return }
        if returnsToCall {
            Haptics.medium()
            appState.restoreMinimisedLiveVoice()
            return
        }
        if needsSetup {
            Haptics.medium()
            appState.settingsLinkRequest = .voice
            return
        }
        guard !isStarting else { return }
        Haptics.medium()
        isStarting = true
        switch context {
        case .home, .bots:
            // A call of its own, like the old drawer's New voice call. Its
            // screen covers the tabs; the list stays where it was.
            Task { @MainActor in
                defer { isStarting = false }
                await startVoice(
                    PendingVoiceIntent(profile: appState.activeProfile, startsFreshConversation: true, source: .newCall)
                )
            }
        case .conversation:
            // Voice in the open chat, as the composer's voice button does.
            Task { @MainActor in
                defer { isStarting = false }
                if let held, !held.isFor(
                    navigation: appState.chatNavigationGeneration,
                    chat: appState.durableComposerDraftKeyOnScreen,
                    sameChat: { appState.composerDraftKeysAreSameChat($0, $1) }
                ) { return }
                await startVoice(
                    PendingVoiceIntent(profile: appState.activeProfile, startsFreshConversation: false, source: .composer)
                )
            }
        case .project(let project):
            // A new chat in the project's folder, then voice in it. Without a
            // folder (the page offers no New conversation either) it's a call
            // of its own rather than a chat outside the project.
            // Under All, a project only another profile has talks in that
            // profile, after the switch to it, as its page's New
            // conversation does; a switch a call or a newer navigation stops
            // starts nothing.
            let owner = project.listedProfile ?? appState.activeProfile
            let seen = appState.chatViewportTransitionGeneration
            let joinsOwner: @MainActor () async -> Bool = {
                guard !AppState.profilesMatch(owner, appState.activeProfile) else { return true }
                return await appState.switchProfile(
                    to: owner,
                    reusing: nil,
                    refusingCallsWith: AppLocalization.string("End the call to open a chat in another profile."),
                    navigationSeenAt: seen
                )
            }
            guard let path = V2VoiceButton.folder(of: project) else {
                Task { @MainActor in
                    defer { isStarting = false }
                    guard await joinsOwner() else { return }
                    await startVoice(
                        PendingVoiceIntent(profile: appState.activeProfile, startsFreshConversation: true, source: .newCall)
                    )
                }
                return
            }
            Task { @MainActor in
                defer { isStarting = false }
                guard await joinsOwner() else { return }
                let previous = appState.activeSessionId
                await appState.createNewSession(cwd: path)
                guard appState.activeSessionId != previous else {
                    reportCouldNotOpen()
                    return
                }
                await startVoice(
                    PendingVoiceIntent(profile: appState.activeProfile, startsFreshConversation: false, source: .composer)
                )
            }
        }
    }

    /// Starts voice, and says so when it couldn't (the connection dropped
    /// between showing the button and the tap).
    private func startVoice(_ intent: PendingVoiceIntent) async {
        let started = await appState.openVoiceConversation(intent)
        if !started, !appState.isConnected {
            appState.errorMessage = AppLocalization.string("Reconnect to Hermes to start voice.")
        }
    }

    /// A chat couldn't be made or opened: say so, unless something already did.
    private func reportCouldNotOpen() {
        guard appState.errorMessage == nil else { return }
        appState.showChatOpenFailure(appState.isConnected
            ? AppLocalization.string("Couldn't open that chat for voice.")
            : AppLocalization.string("Reconnect to Hermes to start voice."))
    }

    /// Opens a bot's Bot Chat and calls the bot in it.
    private func call(_ choice: V2VoiceBotChoice) {
        guard !isStarting else { return }
        guard let bot = V2VoiceButton.bot(choice, in: appState.shownBotRoster) else {
            // Removed or renamed while the menu was open. Bots Home shows
            // its own notice, not a chat's error.
            appState.botsListNotice = AppLocalization.string("Could not open \(choice.label)'s Bot Chat.")
            return
        }
        Haptics.medium()
        isStarting = true
        Task { @MainActor in
            defer { isStarting = false }
            appState.beginOpeningBotChat(bot.name, label: bot.displayLabel)
            let opened = await appState.openBotChatFromList(bot)
            // A failed open says why itself; a superseded one (a newer
            // navigation took over) is no failure, so nothing more is said.
            guard opened else { return }
            await startVoice(
                PendingVoiceIntent(profile: appState.activeProfile, startsFreshConversation: false, source: .composer)
            )
        }
    }

    /// Opens a recent conversation and talks in it.
    private func talk(in sessionID: String) {
        guard !isStarting else { return }
        Haptics.medium()
        isStarting = true
        Task { @MainActor in
            defer { isStarting = false }
            switch await appState.openSessionOutcome(sessionID) {
            case .opened: break
            // A newer navigation took over: not a failure, and not this chat.
            case .superseded: return
            case .failed, .restoreFailed:
                reportCouldNotOpen()
                return
            }
            await startVoice(
                PendingVoiceIntent(profile: appState.activeProfile, startsFreshConversation: false, source: .composer)
            )
        }
    }
}

/// The gold circle when the user swapped it for New chat (Settings >
/// Appearance): a new chat in the current profile, or on a project's page a
/// new chat in its folder. Voice moves to the top bar's New chat slot.
struct V2NewChatButton: View {
    let context: V2VoiceContext
    /// Chats' list is the tab showing: only there does a narrowing to
    /// another dashboard's profile decide where the new chat goes.
    var onChatsList = false
    @EnvironmentObject private var appState: AppState
    @Environment(\.v2MainButtonDiameter) private var mainButtonDiameter
    /// A creation in a project's folder in flight: a second tap doesn't
    /// make a second chat.
    @State private var isCreating = false

    /// A plain new chat answers while Conduit connects, as the pencil does.
    /// One in a project's folder is dimmed while disconnected (a tap would
    /// do nothing) and on the saved copy, which has no live gateway to
    /// create a chat on.
    private var canAct: Bool {
        guard folder != nil else { return appState.canTapNewChat }
        return appState.isConnected && appState.turnState != .synchronizing && appState.offlineChatPresentation == nil
    }

    private var folder: String? {
        if case .project(let project) = context { return V2VoiceButton.folder(of: project) }
        return nil
    }

    /// Under All, a project only another profile has starts in that profile,
    /// after switching to it, matching `V2VoiceButton` (issue 3910).
    static func targetProfile(for context: V2VoiceContext, activeProfile: String) -> String {
        if case .project(let project) = context, let owner = project.listedProfile {
            return owner
        }
        return activeProfile
    }

    private var label: String {
        if case .project(let project) = context, folder != nil {
            return AppLocalization.string("New conversation in \(project.title)")
        }
        return AppLocalization.string("New Chat")
    }

    var body: some View {
        Button {
            let target = Self.targetProfile(for: context, activeProfile: appState.activeProfile)
            guard let path = folder else {
                Haptics.medium()
                // Chats narrowed to another dashboard's profile: its new
                // chat, made and opened there in place, as Chats' own
                // New Chat makes it.
                if onChatsList, case .home = context, let focus = appState.chatsFarProfileInEffect {
                    appState.startNewChatInFarProfile(focus)
                    return
                }
                appState.startNewChat(inProfile: target)
                return
            }
            guard !isCreating else { return }
            isCreating = true
            Haptics.medium()
            appState.dismissSidebarDrawer(opening: true)
            Task { @MainActor in
                defer { isCreating = false }
                await appState.createNewSessionSwitchingIfNeeded(cwd: path, inProfile: target)
            }
        } label: {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 21, weight: .semibold))
                .conduitFixedGlyph()
                .foregroundStyle(Color.black.opacity(0.82))
                .frame(width: mainButtonDiameter, height: mainButtonDiameter)
                .background(Color.conduitAccent, in: Circle())
                .opacity(canAct ? 1 : 0.55)
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!canAct)
        .accessibilityLabel(label)
        .macTooltip(label)
        .accessibilityShowsLargeContentViewer {
            Label(label, systemImage: "square.and.pencil")
        }
    }
}

/// The button's glyph: five dark bars, swaying while a call is live. They
/// stand still without a call (nothing redraws, so the app can idle) and
/// under Reduce Motion.
struct V2VoiceBars: View {
    let isLive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let restingHeights: [CGFloat] = [0.34, 0.62, 0.9, 0.62, 0.34]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !isLive || reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<5, id: \.self) { index in
                    Capsule()
                        .fill(Color.black.opacity(0.82))
                        .frame(width: 3.5, height: 22 * height(index, time: time))
                }
            }
            .frame(height: 22)
        }
        .accessibilityHidden(true)
    }

    private func height(_ index: Int, time: TimeInterval) -> CGFloat {
        let resting = Self.restingHeights[index]
        guard isLive, !reduceMotion else { return resting }
        let wave = sin(time * 6 + Double(index) * 1.1)
        return max(0.22, min(1, resting + CGFloat(wave) * 0.3))
    }
}

private struct V2MainButtonDiameterKey: EnvironmentKey {
    static let defaultValue: CGFloat = V2VoiceButton.diameter
}

extension EnvironmentValues {
    /// The main button's circle (Voice or New chat): 56 pt beside the
    /// floating tabs, the 50 pt of iOS's own controls in a Duo's status
    /// strip (issue 2118).
    var v2MainButtonDiameter: CGFloat {
        get { self[V2MainButtonDiameterKey.self] }
        set { self[V2MainButtonDiameterKey.self] = newValue }
    }
}
