//
//  WorkstreamsGuide.swift
//  Conduit
//
//  The Workstreams guide over a chat's composer (Eric's pick, 2026-12-25:
//  Bar, in the place where the bot's own bar is; Conduit for desktop lands
//  its names in the Bots list). What it's good for, where the names are,
//  only the setup that's missing, then a first try the person sends
//  themselves: one longer job, another while it runs, and back into one of
//  them. DiscoveryGuide.swift has the rules, and says when.
//

import SwiftUI

/// The chat a guide stands in: a bot's Bot Chat, where work starts, or a
/// session of its. Nil elsewhere (a workstream, a group room, a saved copy,
/// another combined dashboard's chat).
struct WorkstreamsGuidePlace: Equatable, Identifiable {
    let profile: String
    let botName: String
    let picture: URL?
    let dashboardID: UUID?
    /// Nil in the Bot Chat, whose session changes as it's compacted.
    let session: String?

    var isBotChat: Bool { session == nil }
    var id: String { "\(dashboardID?.uuidString ?? "")\u{1F}\(profile)\u{1F}\(session ?? "")" }
}

extension AppState {
    var workstreamsGuidePlace: WorkstreamsGuidePlace? {
        guard activeRoomSurface == nil, farChatDashboardID == nil, offlineChatPresentation == nil, !showsPendingNewChat,
              !chatScreenAwaitsAnotherChat, activeWorkstream == nil, let session = activeSessionId, !session.isEmpty else { return nil }
        let botChat = activeBotChatProfile
        let profile = botChat ?? activeChatSessionSummary?.profile ?? activeProfile
        // Nor in a resolved one's chat, opened from a link: its card may not be
        // read. By this bot's list, since two can hold a chat of the same id.
        guard botRoster.contains(where: { $0.name.caseInsensitiveCompare(profile) == .orderedSame }),
              botWork.workstreamProfile(forSession: chatOwnSessionIDs(for: session).union([session]), of: profile) == nil else { return nil }
        return WorkstreamsGuidePlace(
            profile: profile, botName: workBotDisplayName(profile: profile, work: botWork, farDashboardID: nil),
            picture: profileAvatarURL(for: profile), dashboardID: activeDashboardID, session: botChat == nil ? session : nil
        )
    }

    /// Nothing goes on in the chat: no turn, question or call.
    var workstreamsGuideMayCome: Bool {
        isConnected && servesBotWorkSettings && !chatOnScreenIsBusy && pendingClarifyMessageID == nil
            && minimisedLiveVoice == nil && !messages.isEmpty
    }

    /// The bot's workstream on screen, in the chat's place or beside it. It
    /// counts once its chat has opened, messages and all: it may yet fail to.
    var workstreamOnScreenRef: WorkstreamOnScreen? {
        if let open = activeWorkstream {
            guard !chatScreenAwaitsAnotherChat, onChatRuntimeValue(unreachable: false, { !messages.isEmpty }) else { return nil }
            return WorkstreamOnScreen(dashboardID: farChatDashboardID ?? activeDashboardID, profile: open.profile, ref: open.item.ref)
        }
        guard let workBeside, !workBeside.isOpening else { return nil }
        return WorkstreamOnScreen(
            dashboardID: workBeside.owner?.dashboardID ?? activeDashboardID, profile: workBeside.botProfile, ref: workBeside.item.ref
        )
    }
}

struct WorkstreamOnScreen: Equatable {
    /// Another combined dashboard can have a bot and a workstream of the
    /// same names.
    let dashboardID: UUID?
    let profile: String
    let ref: String
}

struct WorkstreamsGuideDock: View {
    /// Its row in the chat's menu.
    static var menuTitle: String { AppLocalization.string("Discover Workstreams", table: .bots) }

    /// Acted on, not observed: what the guide shows of it comes in below.
    let appState: AppState
    let work: BotWorkStore
    let place: WorkstreamsGuidePlace?
    let mayCome: Bool
    let isBusy: Bool
    let onScreen: WorkstreamOnScreen?
    let isTyping: Bool
    let hasWords: Bool
    /// Whether the reader is at the chat's end.
    let chrome: TranscriptScrollChrome

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keyboard = WorkstreamsGuideRules.Keyboard()

    private var room: WorkstreamsGuideRules.Room {
        WorkstreamsGuideRules.room(
            typing: isTyping, hasWords: hasWords, keepsFocusAfterSend: ComposerLayout.keepsFocusAfterSend(), keyboard: keyboard
        )
    }

    var body: some View {
        // A stack, so what's on screen is noted while no guide is.
        VStack(spacing: 0) {
            if let place {
                WorkstreamsGuideView(
                    appState: appState, work: work, place: place, mayCome: mayCome, isBusy: isBusy,
                    workBeside: onScreen, room: room, hasWords: hasWords, chrome: chrome
                )
                .id(place.id)
            }
        }
        .onChange(of: onScreen, initial: true) { _, open in
            guard let open else { return }
            // Another dashboard's goes by what its try had: this list isn't its.
            let read = open.dashboardID == appState.activeDashboardID ? work.snapshot(open.profile) : nil
            DiscoveryGuides.shared.noteOpened(
                open.ref, of: open.profile, on: open.dashboardID, items: read.flatMap { $0.isKept ? nil : $0.items } ?? []
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            withKeyboard { $0.comes(typing: isTyping, keepsFocusAfterSend: ComposerLayout.keepsFocusAfterSend()) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withKeyboard { $0.goes(typing: isTyping, hasWords: hasWords) }
        }
        .onChange(of: [isTyping, hasWords]) { old, new in
            withKeyboard {
                if old[1], !new[1] { $0.wordsWent() }
                if old[0] != new[0] { $0.typingChanged(new[0], keepsFocusAfterSend: ComposerLayout.keepsFocusAfterSend()) }
            }
        }
        .task(id: isTyping && !keyboard.isUp) {
            guard isTyping, !keyboard.isUp else { return }
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { withKeyboard { $0.didntCome() } }
        }
        .task(id: keyboard.waitsForTurn) {
            guard keyboard.waitsForTurn else { return }
            try? await Task.sleep(for: .milliseconds(800))
            if !Task.isCancelled { withKeyboard { $0.stopWaitingForTurn() } }
        }
    }

    /// In the same pass as the keyboard's own room, and at its pace: the
    /// messages go once.
    private func withKeyboard(_ change: (inout WorkstreamsGuideRules.Keyboard) -> Void) {
        var next = keyboard
        change(&next)
        guard next != keyboard else { return }
        withAnimation(ConduitMotion.withKeyboard(reduceMotion: reduceMotion)) { keyboard = next }
    }
}

private struct WorkstreamsGuideView: View {
    typealias Step = WorkstreamsGuideProgress.Step

    let appState: AppState
    @ObservedObject var work: BotWorkStore
    let place: WorkstreamsGuidePlace
    let mayCome: Bool
    let isBusy: Bool
    /// One of the bot's workstreams, open beside the chat.
    let workBeside: WorkstreamOnScreen?
    let room: WorkstreamsGuideRules.Room
    let hasWords: Bool
    @ObservedObject var chrome: TranscriptScrollChrome

    @ObservedObject private var appLanguage = AppLanguageStore.shared
    @Environment(\.v2Shell) private var shell
    @Environment(\.tipsCovered) private var screenCovered
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    private let guides = DiscoveryGuides.shared

    @State private var step: Step?
    /// Typed over: it's gone, and its room stays until the message is sent.
    @State private var isTypedOver = false
    /// Asked for by name with a draft in the composer: it shows all the same.
    @State private var isAskedFor = false
    /// VoiceOver goes to the step's title: asked for by name, or its own
    /// button went with the step before.
    @AccessibilityFocusState private var readsTitle: Bool
    @State private var says: String?
    @State private var readiness = WorkstreamsGuideRules.Readiness.checking
    @State private var settings: BotWorkSettings?
    @State private var isSaving = false
    @State private var saveFailed = false
    @State private var hasPlayed = false
    @State private var offers = false
    /// What this place told the tips' queue: ready or not.
    @State private var toldQueue = false
    /// The place's button says Set It Up: settled as the place opens, so it
    /// doesn't change under a finger. The tap asks again either way.
    @State private var needsSetup = false
    @State private var visit = Visit()
    /// A try kept from before comes up once this chat can show it.
    @State private var resumes = false
    @State private var example: Example?

    private struct Example: Identifiable { let id: Int }

    /// What an answer from Hermes is checked against as it comes back: the
    /// guide may have been put away meanwhile, or have moved on.
    private final class Visit {
        var moves = 0
        var reads = 0
    }

    /// How long a chat has been at rest before the guide offers itself in it.
    private static let offersAfter: Duration = .milliseconds(1500)
    private static let checksPluginEvery: Duration = .seconds(5)
    /// Words typed over the guide are gone and no turn started: they weren't
    /// sent.
    private static let unsentAfter: Duration = .milliseconds(1500)

    private var snapshot: BotWorkSnapshot? { work.snapshot(place.profile) }
    /// Nil until the bot's Hermes has answered: the phone's own copy can be
    /// from before the work there is now.
    private var items: [BotWorkItem]? { snapshot.flatMap { $0.isKept ? nil : $0.items } }
    /// The try's own work that's still there, as it is now.
    private var tried: [BotWorkItem] {
        guard let kept = guides.progress(with: place.profile, on: place.dashboardID) else { return [] }
        return WorkstreamsGuideRules.started(items ?? [], since: kept.known)
    }
    /// Set where the state changes, not on this view: the chat makes its
    /// room in the same animation, instead of jumping there.
    private var animation: Animation { ConduitMotion.makeRoom(reduceMotion: reduceMotion) }

    private var isVisible: Bool {
        guard !isTypedOver, step != nil || says != nil else { return false }
        return room == .shown || (room == .draft && isAskedFor)
    }

    /// A visited tab stays made behind the one shown: a guide there holds
    /// no tip and hides no bar. Nor does one behind Settings in its column.
    private var isChatShown: Bool { shell.isTabActive && !shell.isChatCovered }
    private var isOnScreen: Bool { isVisible && isChatShown }

    /// Its room stays under someone's words where nothing else takes it.
    private var keepsRoom: Bool { step != nil && room == .held || isTypedOver }

    private var mayOffer: Bool {
        mayCome && room == .shown && step == nil && says == nil && !guides.isDone && !BotsHomeGesturesTip.hiddenForTesting
            && isChatShown && !screenCovered && !chrome.inputs.showsJumpToLatest && WorkstreamsGuideRules.neverUsed(snapshot)
    }

    var body: some View {
        VStack(spacing: 0) {
            if isVisible || keepsRoom {
                content
                    .frame(maxWidth: 560)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .frame(maxWidth: .infinity)
                    .opacity(isVisible ? 1 : 0)
                    .allowsHitTesting(isVisible)
                    .accessibilityHidden(!isVisible)
                    // Gone at once as its room goes: it rides up with the
                    // composer, over the messages.
                    .transition(.asymmetric(insertion: .opacity, removal: .opacity.animation(.easeOut(duration: 0.08))))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("guide.workstreams")
            }
        }
        .onAppear(perform: takeUp)
        .onDisappear(perform: leave)
        .onChange(of: guides.asked) { _, asked in if asked != nil, isChatShown { openFromMenu() } }
        .onChange(of: isChatShown) { _, shown in if shown, step == nil { takeUp() } }
        .onChange(of: room) { _, now in roomChanged(now) }
        .onChange(of: hasWords) { _, has in if has { wordsCame() } }
        .onChange(of: isBusy) { _, busy in if busy { sent() } }
        .onChange(of: items) { _, _ in moveOn() }
        .onChange(of: isBusy || room != .shown) { _, waits in if !waits { moveOn() } }
        .onChange(of: workBeside != nil) { _, beside in if beside { close() } else { takeUp() } }
        .onChange(of: isOnScreen && (step == .teaser || step == .place) && !typeSize.isAccessibilitySize, initial: true) { _, shows in
            guides.showsDrawing = shows
        }
        .onChange(of: isOnScreen && step != nil) { _, shows in
            TipQueue.shared.setGuideOpen(shows)
        }
        .task(id: mayOffer) { await offer() }
        .onChange(of: offers && mayOffer) { _, ready in tellQueue(ready) }
        .onChange(of: toldQueue && TipQueue.shared.shows(WorkstreamsGuide.id)) { _, turn in
            if turn { open(.teaser) }
        }
        .task(id: step == .setup) { await watchSetup() }
        .task(id: says) { await letGoOfFarewell() }
        .task(id: isTypedOver && !hasWords && !isBusy) { await letGoOfRoom() }
        .sheet(item: $example) { WorkstreamsExampleSheet(job: $0.id) }
    }

    // MARK: - When

    private func offer() async {
        offers = false
        guard mayOffer else { return }
        try? await Task.sleep(for: Self.offersAfter)
        guard !Task.isCancelled else { return }
        let answer = await read()
        guard !Task.isCancelled, answer == .ready else { return }
        offers = true
    }

    private func tellQueue(_ ready: Bool) {
        guard ready != toldQueue else { return }
        toldQueue = ready
        TipQueue.shared.setReady(WorkstreamsGuide.id, ready)
    }

    /// Led here from a session, or a try under way in this bot's chat.
    private func takeUp() {
        guard place.isBotChat, isChatShown else { return }
        if let leads = guides.leadsTo, leads.profile == place.profile {
            guides.leadsTo = nil
            readiness = leads.readiness
            Task { await read() }
            open(.place)
            return
        }
        guard let kept = guides.progress(with: place.profile, on: place.dashboardID), kept.isActive else { return }
        if kept.step == .setup {
            Task { await read() }
            open(.setup)
        } else if kept.step == .done {
            open(.done)
        } else {
            // Back where it was left, or further: its work may have started
            // while another chat was on screen.
            resumes = true
            moveOn()
        }
    }

    private func leave() {
        visit.moves += 1
        tellQueue(false)
        TipQueue.shared.setGuideOpen(false)
        guides.showsDrawing = false
    }

    private func openFromMenu() {
        Task { await read() }
        isAskedFor = true
        guard place.isBotChat, let kept = guides.progress(with: place.profile, on: place.dashboardID) else {
            open(.teaser)
            return readTitle()
        }
        let next = WorkstreamsGuideRules.resumed(kept, items: items)
        if next == .teaser { guides.keep(nil) }
        open(next, resuming: kept.isActive && next == kept.step)
        readTitle()
    }

    /// Once the menu it was picked from has gone and the title is drawn.
    private func readTitle() {
        guard UIAccessibility.isVoiceOverRunning else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            readsTitle = step != nil
        }
    }

    /// The first try goes on by the work the bot really started.
    private func moveOn() {
        guard place.isBotChat, let items,
              let kept = guides.progress(with: place.profile, on: place.dashboardID), kept.isActive else { return }
        let known = WorkstreamsGuideRules.withWork(kept, items: items)
        if known != kept { guides.keep(known) }
        // The second one started with the first open beside the chat: that's
        // back in one already, with nothing left to learn once it closes.
        // Another dashboard's isn't this bot's: this list says nothing of it.
        if let workBeside, workBeside.dashboardID == place.dashboardID {
            guides.noteOpened(workBeside.ref, of: workBeside.profile, on: workBeside.dashboardID, items: items)
        }
        guard !isBusy, room == .shown, workBeside == nil else { return }
        let comesBack = resumes && step == nil
        resumes = false
        let next = WorkstreamsGuideRules.step(after: known, items: items)
        // Every one it started was put away: there's none to open. It's back
        // with the next.
        if next == .open, WorkstreamsGuideRules.started(items, since: known.known).isEmpty {
            resumes = true
            if step == .open { close() }
        } else if next != known.step || comesBack {
            open(next, resuming: next == known.step)
        }
    }

    /// New words, not a draft that already waited in the composer: asked for
    /// over one of those, the guide outlives a tap into the box.
    private func wordsCame() {
        if room != .draft { isAskedFor = false }
        roomChanged(room)
    }

    private func roomChanged(_ now: WorkstreamsGuideRules.Room) {
        if now == .given || now == .held, !hasWords { isAskedFor = false }
        // A keyboard that came late has the room after all.
        if now == .given { isTypedOver = false }
        // Words typed over it put it away for good; in a try they're part of it.
        guard let step, !step.isTry else { return }
        switch now {
        case .held where hasWords && !isAskedFor:
            guides.finish()
            isTypedOver = true
        case .given where hasWords && !isAskedFor:
            guides.finish()
            close()
        case .draft where !isAskedFor && !isTypedOver:
            guides.finish()
            close()
        default: break
        }
    }

    // MARK: - Steps

    /// `resuming`: the try goes on as it was kept, not a new one.
    private func open(_ next: Step, resuming: Bool = false) {
        visit.moves += 1
        withAnimation(animation) {
            says = nil
            saveFailed = false
            isTypedOver = false
            hasPlayed = false
            needsSetup = readiness != .ready && readiness != .checking
            step = next
        }
        guard next != .teaser, next != .place else { return }
        var kept = guides.progress(with: place.profile, on: place.dashboardID)
            ?? WorkstreamsGuideProgress(step: next, dashboardID: place.dashboardID, profile: place.profile)
        kept.step = next
        kept.isActive = true
        if next == .ask, !resuming {
            kept.known = (items ?? []).map(\.ref)
            kept.tried = []
            kept.unread = items == nil ? true : nil
            kept.startedAt = Date()
        }
        guides.keep(kept)
    }

    /// A turn started, from here or elsewhere: the guide goes for good, as it
    /// does for words, and the chat has its room. In a try it's part of it.
    private func sent() {
        if let step, !step.isTry { guides.finish() }
        close()
    }

    /// Out of the chat, its room too.
    private func close() {
        visit.moves += 1
        withAnimation(animation) {
            step = nil
            says = nil
            isTypedOver = false
            isAskedFor = false
        }
    }

    private func putAway() {
        Haptics.light()
        visit.moves += 1
        guides.finish()
        // Another bot's try goes on in its own chat.
        if var kept = guides.progress(with: place.profile, on: place.dashboardID) {
            // Back at the same step from the chat's menu.
            kept.isActive = false
            guides.keep(kept)
        }
        withAnimation(animation) {
            step = nil
            says = AppLocalization.string("It’s in the chat’s ••• menu, as Discover Workstreams.", table: .bots)
        }
        if let says { UIAccessibility.post(notification: .announcement, argument: says) }
    }

    /// "It's in the menu" stays long enough to read.
    private func letGoOfFarewell() async {
        guard says != nil, step == nil else { return }
        try? await Task.sleep(for: .milliseconds(3600))
        guard !Task.isCancelled, step == nil else { return }
        withAnimation(animation) { says = nil }
    }

    /// No empty room stays for words that were deleted.
    private func letGoOfRoom() async {
        guard isTypedOver, !hasWords, !isBusy else { return }
        try? await Task.sleep(for: Self.unsentAfter)
        if !Task.isCancelled { close() }
    }

    /// Only the newest answer is shown: a slow one says what was so before
    /// the switch was pressed.
    @discardableResult
    private func read() async -> WorkstreamsGuideRules.Readiness {
        guard appState.servesBotWorkSettings else {
            readiness = appState.isConnected ? .plugin : .unknown
            return readiness
        }
        visit.reads += 1
        let turn = visit.reads
        let answer = await appState.loadBotWorkSettings(profile: place.profile)
        let answered = WorkstreamsGuideRules.readiness(answer)
        guard turn == visit.reads else { return answered }
        settings = answer
        readiness = answered
        return answered
    }

    /// The plugin's page was open over the chat, or its install goes on.
    private func watchSetup() async {
        while step == .setup, !Task.isCancelled {
            let now = await read()
            guard !Task.isCancelled, step == .setup else { return }
            if now == .ready { return open(.ask) }
            guard now == .plugin || now == .unknown else { return }
            try? await Task.sleep(for: Self.checksPluginEvery)
        }
    }

    private func go() {
        Haptics.light()
        guides.finish()
        let asked = visit.moves
        Task {
            let now = readiness == .ready ? .ready : await read()
            guard asked == visit.moves else { return }
            open(now == .ready ? .ask : .setup)
            readTitle()
        }
    }

    private func turnOn() {
        guard let old = settings, !isSaving else { return }
        var new = old
        new.policy = .lookups
        isSaving = true
        saveFailed = false
        let asked = visit.moves
        visit.reads += 1
        Task {
            let saved = await appState.saveBotWorkSettings(new, from: old, profile: place.profile)
            isSaving = false
            visit.reads += 1
            guard let saved else {
                saveFailed = true
                return
            }
            settings = saved
            readiness = WorkstreamsGuideRules.readiness(saved)
            guard asked == visit.moves else { return }
            if readiness == .ready {
                open(.ask)
                readTitle()
            } else {
                saveFailed = true
            }
        }
    }

    private func pick(_ text: String) {
        Haptics.selection()
        guard room == .shown else {
            let words = AppLocalization.string("Your draft is still in the message box. Send or clear it first.", table: .bots)
            says = words
            ChatAnnouncement.post(words)
            return
        }
        appState.prefillComposer(text)
    }

    // MARK: - What it says

    @ViewBuilder
    private var content: some View {
        if let step {
            VStack(spacing: 8) {
                switch step {
                case .teaser: teaser
                case .place: whereItIs
                case .setup: setup
                case .ask, .askAgain: ask(again: step == .askAgain)
                case .open: openOne
                case .done: done
                }
                if step == .teaser || step == .place, !typeSize.isAccessibilitySize { story }
            }
            .id(step)
            .transition(.opacity)
        } else if let says {
            line(says).padding(.vertical, 8)
        }
    }

    private func title(_ text: String) -> some View {
        Text(text)
            .scaledFont(.headline)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($readsTitle)
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .scaledFont(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
    }

    private func actions(_ main: String? = nil, notNow: Bool = true, act: @escaping () -> Void = {}) -> some View {
        HStack(spacing: 8) {
            if let main {
                Button(action: act) {
                    Text(main).scaledFont(.subheadline.weight(.semibold)).foregroundStyle(Color.conduitAccent)
                        .padding(.horizontal, 12).frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("guide.workstreams.go")
            }
            if notNow {
                Button(action: putAway) {
                    Text(AppLocalization.string("Not now")).scaledFont(.subheadline).foregroundStyle(.secondary)
                        .padding(.horizontal, 12).frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("guide.workstreams.notNow")
            }
        }
        .buttonStyle(.plain)
    }

    private var story: some View {
        WorkstreamsStory(
            botName: place.botName,
            rests: step == .place || hasPlayed,
            onOpen: step == .place ? { example = Example(id: $0) } : nil,
            onEnd: {
                hasPlayed = true
                guides.finish()
            },
            face: { size in
                ProfileAvatarView(profile: place.profile, displayName: place.botName, url: place.picture, size: size)
            }
        )
    }

    @ViewBuilder
    private var teaser: some View {
        title(AppLocalization.string("Ask for the next thing while the first one runs", table: .bots))
        if place.isBotChat {
            line(AppLocalization.string("Bigger jobs each get their own workstream, named over the message box. Tap one to go back into it, and hear from each when it’s done.", table: .bots))
            actions(AppLocalization.string("Show me where", table: .bots)) {
                Haptics.light()
                guides.finish()
                open(.place)
                readTitle()
            }
        } else {
            line(AppLocalization.string("In a bot’s chat, bigger jobs each get their own workstream. Go back into one to change it, and hear from each when it’s done.", table: .bots))
            actions(AppLocalization.string("Open \(place.botName)’s Chat", table: .bots)) {
                Haptics.light()
                guides.finish()
                guides.leadsTo = (place.profile, readiness)
                appState.openAppLink(.bot(profile: place.profile))
            }
        }
    }

    @ViewBuilder
    private var whereItIs: some View {
        title(AppLocalization.string("Each one gets a name here", table: .bots))
        line(AppLocalization.string("Tap one to go back into it. These two are an example.", table: .bots))
        let next = needsSetup ? AppLocalization.string("Set It Up", table: .bots) : AppLocalization.string("Try it", table: .bots)
        actions(next, act: go)
    }

    @ViewBuilder
    private var setup: some View {
        switch readiness {
        case .plugin:
            title(AppLocalization.string("Install the Conduit plugin", table: .bots))
            line(AppLocalization.string("\(place.botName) needs it on its Hermes to run work in the background.", table: .bots))
            actions(AppLocalization.string("Open Conduit Plugin", table: .bots)) { appState.settingsLinkRequest = .plugin }
        case .unavailable(let reason):
            title(AppLocalization.string("Workstreams can’t run on this Hermes.", table: .bots))
            line(reason)
            actions()
        case .unknown:
            title(AppLocalization.string("Couldn’t load the work settings.", table: .bots))
            actions(AppLocalization.string("Try Again")) {
                let asked = visit.moves
                Task { if await read() == .ready, asked == visit.moves { open(.ask) } }
            }
        case .checking, .ready, .off:
            title(AppLocalization.string("Let \(place.botName) start workstreams", table: .bots))
            Toggle(isOn: Binding(get: { readiness == .ready }, set: { if $0 { turnOn() } })) {
                Text(AppLocalization.string("Coordinate Work", table: .bots)).scaledFont(.subheadline.weight(.semibold))
            }
            .fixedSize()
            .tint(Color.conduitAccent)
            .disabled(isSaving || readiness != .off)
            line(AppLocalization.string("\(place.botName) starts a chat of its own for longer tasks, works on them in the background, and tells you in its Bot Chat when they’re done.", table: .bots))
            if saveFailed {
                Text(AppLocalization.string("Couldn’t save that change. Try again.", table: .bots))
                    .scaledFont(.footnote)
                    .foregroundStyle(Color.conduitAttention)
            }
            actions()
        }
    }

    @ViewBuilder
    private func ask(again: Bool) -> some View {
        let starters = again
            ? [AppLocalization.string("Also, help me draft a toast for my sister’s wedding.", table: .bots),
               AppLocalization.string("Also, write to my landlord about the cold radiators.", table: .bots)]
            : [AppLocalization.string("Compare home internet plans for my address.", table: .bots),
               AppLocalization.string("Plan a weekend at a lake for under $300.", table: .bots)]
        if again {
            title(AppLocalization.string("Now ask for something else", table: .bots))
            if let goesOn = tried.first(where: \.isWorking) {
                line(AppLocalization.string("\(name(goesOn)) keeps going. This is still the same chat.", table: .bots))
            } else {
                line(AppLocalization.string("This is still the same chat.", table: .bots))
            }
        } else {
            title(AppLocalization.string("Start one thing that takes a while", table: .bots))
            line(AppLocalization.string("Pick one to put it in the message box, or write your own.", table: .bots))
        }
        ForEach(starters, id: \.self) { text in
            Button { pick(text) } label: {
                Text(text)
                    .scaledFont(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.conduitAccent.opacity(0.4), lineWidth: 1) }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        line(says ?? AppLocalization.string("Nothing starts until you send it.", table: .bots))
        actions()
    }

    @ViewBuilder
    private var openOne: some View {
        let tried = tried
        if let newest = tried.last {
            title(AppLocalization.string("Open \(name(newest)) to change it", table: .bots))
            if let goesOn = tried.dropLast().first(where: \.isWorking) {
                line(AppLocalization.string("\(name(goesOn)) keeps going meanwhile. Each one tells you here when it’s done.", table: .bots))
            } else {
                line(AppLocalization.string("Each one tells you here when it’s done.", table: .bots))
            }
            actions()
        }
    }

    @ViewBuilder
    private var done: some View {
        title(AppLocalization.string("One chat, two threads", table: .bots))
        line(AppLocalization.string("Open one again any time. Quick questions, \(place.botName) still answers right here.", table: .bots))
        actions(AppLocalization.string("Done"), notNow: false) {
            Haptics.light()
            guides.finish()
            guides.keep(nil)
            close()
        }
    }

    private func name(_ item: BotWorkItem) -> String { BotWorkBarList.shortName(item.shownTitle) }
}
