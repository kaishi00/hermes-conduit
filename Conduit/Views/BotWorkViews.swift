//
//  BotWorkViews.swift
//  Conduit
//
//  Bot workstreams in the app: the Work panel All opens from the bar over a
//  bot's composer (BotWorkBar.swift; a sheet on a phone, a column beside the
//  chat on a wide window), with Pinned, Active, Recent and the Resolved
//  list, and what a workstream's own chat shows: where it stands under its
//  title, and Stop, Continue or Check first while it needs them. The user's
//  actions go straight to the workstream through the plugin, with no Bot
//  Chat turn.
//

import SwiftUI

/// Reads a bot's work while something shows it: often while work runs,
/// now and then otherwise, and once for a bot whose workstreams are off.
/// Its tab hidden, the chat it's in covered (Settings in the chat column,
/// Back to the list) or the app in the background, it stops, and reads
/// again at once when it shows (#1827).
private struct BotWorkRefresh: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Environment(\.v2Shell) private var shell
    @Environment(\.scenePhase) private var scenePhase
    let profile: String
    var farDashboardID: UUID? = nil
    /// In a chat, so covering the chat hides it. Bots Home's overview isn't.
    let inChat: Bool
    /// Off for a bot this dashboard's store doesn't keep (another combined
    /// dashboard's, on its Bot's Screen).
    var enabled = true
    /// A workstream shown here is one tap away: their newest pages are read
    /// ahead while it is.
    var readsAhead = false

    static let busyInterval: UInt64 = 5_000_000_000
    static let idleInterval: UInt64 = 20_000_000_000

    func body(content: Content) -> some View {
        // Keyed on the bot's work being on too: turned on in Edit Bot,
        // its reads start again.
        let work = appState.workStore(for: farDashboardID)
        let connected = appState.workDashboardIsConnected(for: farDashboardID)
        let serves = appState.workDashboardServesWorkstreams(for: farDashboardID)
        let isOn = work.snapshot(profile)?.isOn ?? true
        let shows = enabled && shell.isTabActive && scenePhase != .background
            && !(inChat && appState.showSidebar && !shell.hasChatBeside)
        let place = "\(farDashboardID?.uuidString ?? "")\u{1F}\(profile)\u{1F}\(connected)\u{1F}\(serves)\u{1F}\(isOn)\u{1F}\(shows)"
        content.task(id: place) {
            guard shows else { return }
            while !Task.isCancelled {
                await appState.runOnWorkDashboard(farDashboardID) {
                    await appState.refreshBotWork(profile: profile)
                }
                let snapshot = work.snapshot(profile)
                // Off: nothing to watch until the chat opens again.
                if snapshot?.isOn == false { return }
                let busy = snapshot?.goesOn ?? false
                try? await Task.sleep(nanoseconds: busy ? Self.busyInterval : Self.idleInterval)
            }
        }
        // Beside the list's own reads, so a page on its way holds none of
        // them up, and over with the view as they are. A pass with nothing
        // changed asks Hermes for nothing.
        .task(id: "\(place)\u{1F}\(readsAhead)\u{1F}\(work.snapshot(profile) != nil)") {
            guard readsAhead, shows, isOn else { return }
            while !Task.isCancelled {
                await appState.readWorkstreamsAhead(profile: profile, in: farDashboardID)
                try? await Task.sleep(nanoseconds: Self.busyInterval)
            }
        }
    }
}

extension View {
    func refreshesBotWork(
        profile: String, farDashboardID: UUID? = nil, inChat: Bool = true, enabled: Bool = true, readsAhead: Bool = false
    ) -> some View {
        modifier(BotWorkRefresh(
            profile: profile, farDashboardID: farDashboardID, inChat: inChat, enabled: enabled, readsAhead: readsAhead
        ))
    }
}

/// How a piece of work looks: its color and its mark.
enum BotWorkLook {
    static func tint(_ item: BotWorkItem) -> Color {
        if item.isResolvedUnfinished { return .secondary }
        if !item.screenAsk.isEmpty, !item.isClosed { return .orange }
        switch item.status {
        case "needs_you", "interrupted": return .orange
        case "failed": return .red
        // Each status its own color, gold left for buttons (Eric 2026-11-20,
        // the desktop's card D): ready green, working blue, done grey.
        case "ready": return .green
        case "starting", "running", "waiting": return .blue
        default: return .secondary
        }
    }

    /// The line under a work row's title, on the Work panel and Bots
    /// Home: what it's doing, else why it stopped, else where it stands.
    static func subtitle(_ item: BotWorkItem, botName: String) -> String {
        // Resolved before it finished: "Resolved", not where it was left.
        if item.isResolvedUnfinished { return item.statusText }
        if item.isClosed {
            return item.resolvedBy == "bot" ? AppLocalization.string("\(item.statusText) · resolved by \(botName)", table: .bots)
                : AppLocalization.string("\(item.statusText) · resolved by you", table: .bots)
        }
        if !item.screenAsk.isEmpty {
            return AppLocalization.string("Needs you on the screen · \(item.screenAsk)", table: .bots)
        }
        // Waiting on the user says so first, then the step it stopped at:
        // the step alone read as work still going.
        if item.status == "needs_you" {
            if let doing = item.doing { return AppLocalization.string("Needs you · \(doing)", table: .bots) }
            // No step to name: what it stopped on, when it said.
            if !item.error.isEmpty { return AppLocalization.string("Needs you · \(item.error)", table: .bots) }
            return item.statusText
        }
        if let doing = item.doing { return doing }
        if item.needsYou, !item.error.isEmpty {
            return AppLocalization.string("Needs you · \(item.error)", table: .bots)
        }
        if !item.error.isEmpty, item.status != "done" { return "\(item.statusText) · \(item.error)" }
        return item.statusText
    }

    static func symbol(_ item: BotWorkItem) -> String {
        if item.isResolvedUnfinished { return "archivebox" }
        if !item.screenAsk.isEmpty, !item.isClosed { return "display" }
        switch item.status {
        case "needs_you", "interrupted": return "exclamationmark"
        case "failed": return "xmark"
        case "ready", "done": return "checkmark"
        case "stopped": return "stop.fill"
        case "waiting": return item.isForItsBot ? "eye" : "hourglass"
        case "running" where item.isHeldUp: return "hourglass"
        case "starting", "running": return workingSymbol
        default: return "circle"
        }
    }

    static let workingSymbol = "arrow.triangle.2.circlepath"

    /// Whether the work is going on now, so its mark is the working orb
    /// rather than a still symbol (an orb is a bot at work, Eric 2026-11-29).
    static func drawsOrb(_ item: BotWorkItem) -> Bool {
        symbol(item) == workingSymbol
    }

    /// A model's reply as the panel shows it: inline Markdown (bold, code,
    /// links) drawn, headings' marks and list dashes tidied.
    static func rendered(_ text: String) -> AttributedString {
        let lines = text.components(separatedBy: "\n").map { line -> String in
            var line = line
            if let range = line.range(of: #"^\s{0,3}#{1,6}\s+"#, options: .regularExpression) {
                line.removeSubrange(range)
            }
            if let range = line.range(of: #"^\s*[-*+]\s+"#, options: .regularExpression) {
                line.replaceSubrange(range, with: "• ")
            }
            return line
        }
        let tidy = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: MarkdownTildes.escapingLone(tidy), options: options)) ?? AttributedString(tidy)
    }
}

/// Under a workstream's title: where it stands, and how far its checklist
/// got. Words only: Back and the bar over the composer go to its bot, and a
/// thin line to tap against the title scrolled the chat to its top.
struct WorkstreamTitleLine: View {
    let item: BotWorkItem
    let botName: String

    var body: some View {
        HStack(spacing: 5) {
            BotWorkGlyph(item: item, orbSize: 13, relativeTo: .caption2)
                .scaledFont(.caption2.weight(.bold))
            Text(item.titleStatus)
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(item.needsYou ? Color.orange : Color.secondary)
                .lineLimit(1)
        }
        .frame(minHeight: 18)
        // Capped as the chat's other title lines are (one line's room).
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppLocalization.string("\(botName)’s work · \(item.ref) · \(item.titleStatus)", table: .bots))
        .accessibilityIdentifier("workstream.status")
    }
}

/// What a workstream's title shows of it. Watches the bots' work itself, so
/// the toolbar redraws only when this does. A Bot Chat's work is in the bar
/// over its composer (BotWorkBar).
struct BotWorkTitleStatus: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var work: BotWorkStore
    var farDashboardID: UUID? = nil

    var body: some View {
        if appState.chatBotChatProfile == nil, let workstream = appState.activeWorkstream {
            WorkstreamTitleLine(
                item: workstream.item,
                botName: appState.workBotDisplayName(profile: workstream.profile, work: work, farDashboardID: farDashboardID)
            )
        }
    }
}

/// The bot's work: Pinned, Active, then Recent, and the way to what was
/// resolved. Each row opens to its checklist and what the user can do with
/// it; a swipe or a long press pins or resolves it.
struct BotWorkPanel: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var work: BotWorkStore
    let profile: String
    var farDashboardID: UUID? = nil
    let onClose: () -> Void
    /// The Bot Overview draws the bot's own header above the list.
    var showsHeader = true
    /// Rows opened and replies being typed, by ref, here rather than in
    /// each row: a row that moves between sections keeps them.
    @State private var expanded: Set<String> = []
    @State private var replies: [String: String] = [:]
    @State private var showsAllRecent = false
    @State private var showsResolved = false
    /// What the Bot Chat did to keep the work in step, in place of the
    /// list, and the entry whose lines are shown.
    @State private var showsCoordination = false
    @State private var whyItem: BotWorkCoordination.Item?
    /// The bot's work settings, read only while the tip on its helper model
    /// could show; nil until Hermes answers, and no tip until then.
    @State private var helperSettings: BotWorkSettings?
    @State private var choosesHelper = false
    /// What this panel told the tips' queue.
    @State private var toldTip = false
    /// Runs just before a row opens a workstream's chat (the Bots Home
    /// overview arms the zoom with it).
    var onWillOpen: (() -> Void)? = nil
    /// Beside its Bot Chat: a workstream opens here, in the list's place,
    /// with Back to it (issue 3771, mockup A; AppState+WorkBeside.swift).
    var opensWorkstreamsBeside = false

    static let recentShown = 3
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.v2Shell) private var shell
    @Environment(\.tipsCovered) private var screenCovered

    /// The list as it was when a card was swiped, shown until the swipe has
    /// closed. iOS keeps a swiped row in its place until then: moved sooner it
    /// was thrown down the list, hung over the others and jumped, and fading
    /// out and in it smeared through them (Eric on Gridania, 2026-12-24).
    @State private var held: BotWorkSnapshot?
    @State private var holds = 0
    /// iOS lets go of the row 0.79 s after the tap (measured on iOS 27.2).
    static let swipeCloses: Duration = .milliseconds(850)

    /// Never the held list's: the swipe itself may have changed how many are
    /// free, and the line under the title already doesn't say.
    private var freeText: String? { work.snapshot(profile)?.freeText }

    private func holdUntilSwipeCloses() {
        held = held ?? work.snapshot(profile)
        holds += 1
        let hold = holds
        Task {
            try? await Task.sleep(for: Self.swipeCloses)
            // Another card was swiped meanwhile: its own hold ends this one.
            if holds == hold { held = nil }
        }
    }

    /// A line of the open list: a section's heading, or a card, which keeps
    /// its id whatever section it's in, so it glides there.
    enum Line: Identifiable, Equatable {
        enum Section: String { case pinned, active, recent }
        case heading(Section)
        case card(BotWorkItem)

        var id: String {
            switch self {
            case .heading(let section): return "heading:\(section.rawValue)"
            case .card(let item): return "card:\(item.id)"
            }
        }
    }

    /// Pinned, active and recent work under their headings, only the newest
    /// of recent until Show all.
    static func lines(_ snapshot: BotWorkSnapshot, allRecent: Bool = false) -> [Line] {
        let sections: [(Line.Section, [BotWorkItem])] = [
            (.pinned, snapshot.pinned), (.active, snapshot.active),
            (.recent, allRecent ? snapshot.recent : Array(snapshot.recent.prefix(recentShown))),
        ]
        return sections.flatMap { section, items in items.isEmpty ? [] : [.heading(section)] + items.map(Line.card) }
    }

    /// Opens a row's workstream: here when the panel is beside its Bot
    /// Chat, else in the chat's own column.
    private func open(_ item: BotWorkItem) {
        // Opened over that workstream's own chat: it's under the list.
        if !opensWorkstreamsBeside, appState.isOnScreen(workstream: item.sessionID, profile: profile, in: farDashboardID) {
            onClose()
            return
        }
        onWillOpen?()
        if opensWorkstreamsBeside {
            appState.openWorkstreamBeside(item, profile: profile, in: farDashboardID)
        } else {
            appState.openWorkstream(item, profile: profile, in: farDashboardID)
        }
    }

    /// The workstream this panel shows in the list's place, if any.
    private var shownWorkstream: WorkBesideChat? {
        guard opensWorkstreamsBeside, let shown = appState.workBeside, shown.botProfile == profile,
              shown.farDashboardID == farDashboardID else { return nil }
        return shown
    }

    private var botName: String {
        appState.workBotDisplayName(profile: profile, work: work, farDashboardID: farDashboardID)
    }

    private var targetIsConnected: Bool {
        appState.workDashboardIsConnected(for: farDashboardID)
    }

    private func row(_ item: BotWorkItem) -> some View {
        BotWorkRow(
            work: work, item: item, profile: profile, farDashboardID: farDashboardID,
            isActing: work.isActing(item.ref, profile: profile),
            expanded: Binding(
                get: { expanded.contains(item.ref) },
                set: { if $0 { expanded.insert(item.ref) } else { expanded.remove(item.ref) } }
            ),
            reply: Binding(
                get: { replies[item.ref] ?? "" },
                set: { replies[item.ref] = $0.isEmpty ? nil : $0 }
            ),
            willOpen: onWillOpen,
            open: { open(item) }
        )
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if item.manage.contains(.pin) {
                manageButton(item, .pin, swiped: true)
            } else if item.manage.contains(.unpin) {
                manageButton(item, .unpin, swiped: true)
            }
        }
        // Resolve takes a tap after the swipe, so a long swipe never files
        // work away by accident.
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if item.manage.contains(.resolve) {
                manageButton(item, .resolve)
            } else if item.manage.contains(.reopen) {
                manageButton(item, .reopen)
            }
        }
        .contextMenu {
            ForEach(item.manage, id: \.self) { action in
                manageButton(item, action)
            }
            if item.kind == .workstream, !item.sessionID.isEmpty {
                Button {
                    open(item)
                } label: {
                    Label(AppLocalization.string("Open \(item.ref)’s chat", table: .bots), systemImage: "bubble.left.and.bubble.right")
                }
            }
        }
    }

    private func manageButton(_ item: BotWorkItem, _ action: BotWorkItem.Action, swiped: Bool = false) -> some View {
        let (title, symbol, tint): (String, String, Color) = {
            switch action {
            case .pin: return (AppLocalization.string("Pin"), "pin", .orange)
            case .unpin: return (AppLocalization.string("Unpin"), "pin.slash", .gray)
            case .resolve: return (AppLocalization.string("Mark as resolved", table: .bots), "checkmark.circle", .green)
            case .leaveAlone: return (AppLocalization.string("Keep \(botName) out of this", table: .bots), "hand.raised", .gray)
            case .coordinate: return (AppLocalization.string("Let \(botName) coordinate this", table: .bots), "point.3.connected.trianglepath.dotted", .blue)
            default: return (AppLocalization.string("Reopen", table: .bots), "arrow.uturn.backward.circle", .conduitAccent)
            }
        }()
        return Button {
            Haptics.light()
            if swiped { holdUntilSwipeCloses() }
            Task {
                await appState.runOnWorkDashboard(farDashboardID) {
                    await appState.actOnWorkstream(item, profile: profile, action: action)
                }
            }
        } label: {
            Label(title, systemImage: symbol)
        }
        .tint(tint)
        .disabled(work.isActing(item.ref, profile: profile) || !targetIsConnected)
    }

    /// Settings' group name over its cards (see Sheets in Settings' look),
    /// as a row rather than a section header: a plain list pins headers,
    /// and this one, with no fill, would float over the cards scrolling
    /// under it.
    private func sectionHeader(_ title: String, symbol: String, tint: Color) -> some View {
        SettingsSectionHeader(title: title, symbol: symbol, tint: tint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 10, leading: 4, bottom: 2, trailing: 16))
    }

    var body: some View {
        // A stack, not a Group: a Group hands its modifiers to each child,
        // so the list leaving for a workstream would run the onDisappear
        // below and close the workstream it just opened.
        VStack(spacing: 0) {
            if let shownWorkstream {
                BotWorkBesideChat(work: work, shown: shownWorkstream)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                listBody
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .animation(ConduitMotion.response, value: shownWorkstream?.item.sessionID)
        // Read on behind a workstream shown in its place too: its waiting
        // line follows the list.
        .announcesError(work.refusal(profile), key: work.refusalKey(profile), alreadyThere: true)
        .refreshesBotWork(profile: profile, farDashboardID: farDashboardID, inChat: showsHeader, readsAhead: showsHeader)
        // The panel going (closed, the Bot Chat left) takes its workstream
        // with it: it opens on the list next time.
        .onDisappear { if opensWorkstreamsBeside { appState.closeWorkBeside() } }
    }

    // MARK: The tip on the helper model

    /// Two or more workstreams open for a bot whose settings open here:
    /// another combined dashboard's are changed on its own.
    private var asksForHelperTip: Bool {
        farDashboardID == nil && !HelperModelTip.shared.isDone && !BotsHomeGesturesTip.hiddenForTesting
            && appState.isConnected && appState.servesBotWorkSettings && HelperModelTip.openWork(work.snapshot(profile)) >= 2
    }

    /// Not while its list isn't the one shown (Resolved, Coordination, a tab
    /// kept made behind another), where it would only hold up other tips, nor
    /// under a banner over the main screen, which the overview's sheet is above.
    private var wantsHelperTip: Bool {
        guard asksForHelperTip,
              TipQueue.panelReady(openListShown: !showsResolved && !showsCoordination, tabActive: shell.isTabActive,
                                  besideChat: showsHeader, screenCovered: screenCovered) else { return false }
        return helperSettings?.wantsHelperTip(openWork: HelperModelTip.openWork(work.snapshot(profile))) == true
    }

    @ViewBuilder
    private var helperTip: some View {
        if wantsHelperTip, TipQueue.shared.shows(HelperModelTip.id), let use = helperSettings?.helperUse {
            HelperModelTipCard(botName: botName, use: use) {
                Haptics.selection()
                choosesHelper = true
            } onDismiss: {
                Haptics.light()
                finishHelperTip()
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .transition(.opacity)
        }
    }

    private func finishHelperTip() {
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { HelperModelTip.shared.finish() }
    }

    private func tellTipQueue(_ ready: Bool) {
        guard ready != toldTip else { return }
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            toldTip = ready
            TipQueue.shared.setReady(HelperModelTip.id, ready)
        }
    }

    private var listBody: some View {
        VStack(spacing: 0) {
            if showsHeader || showsResolved || showsCoordination {
                header
            }
            if let refusal = work.refusal(profile) {
                Text(refusal)
                    .scaledFont(.footnote)
                    .foregroundStyle(Color.conduitAttention)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
            }
            if showsResolved {
                resolvedList
            } else if showsCoordination {
                coordinationList
            } else {
                openList
            }
        }
        .sheet(item: $whyItem) { item in
            // The entry as the list has it now: a send that arrives, or an
            // answer to what was asked, shows while the sheet is open.
            BotWorkWhySheet(
                item: work.snapshot(profile)?.coordination?.items.first { $0.id == item.id } ?? item,
                botName: botName
            )
        }
        .task(id: asksForHelperTip && !choosesHelper) {
            // Read anew each time: after a reconnect, or back from the
            // settings, a pick made or work that closed meanwhile counts.
            helperSettings = nil
            guard asksForHelperTip, !choosesHelper else { return }
            for wait in 0... {
                let lists = work.listsRead[profile, default: 0]
                if let read = await appState.loadBotWorkSettings(profile: profile), !Task.isCancelled {
                    await appState.refreshBotWork(profile: profile)
                    if Task.isCancelled { return }
                    // Only beside a list Hermes gave since: a read that
                    // failed left the earlier one up.
                    if work.listsRead[profile, default: 0] > lists {
                        helperSettings = read
                        return
                    }
                }
                try? await Task.sleep(for: .seconds(min(60, 5 << min(wait, 4))))
                if Task.isCancelled { return }
            }
        }
        .onChange(of: wantsHelperTip, initial: true) { _, wants in tellTipQueue(wants) }
        // Edit Bot > Work with the helper's page over it, for this bot.
        .sheet(isPresented: $choosesHelper) {
            NavigationStack {
                BotWorkSettingsView(profile: profile, botName: botName, opensHelper: true, onOpenedHelper: finishHelperTip)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(AppLocalization.string("Done")) { choosesHelper = false }
                        }
                    }
            }
            .environmentObject(appState)
        }
        // Settings' backdrop beside a Bot Chat (see Sheets in Settings'
        // look). In the Bot Overview the sheet's own shows through, so the
        // header and the list are one surface, with no seam between them.
        .background {
            if showsHeader { SettingsBackdrop().ignoresSafeArea() }
        }
        // A refusal belongs to the panel it was tapped in. The Resolved
        // list stays, so a resolved workstream opened from it knows its
        // chat; it's read again when it shows.
        .onDisappear {
            work.setRefusal(nil, profile: profile)
            tellTipQueue(false)
        }
        .accessibilityIdentifier("botWork.panel")
    }

    private var header: some View {
        HStack(spacing: 12) {
            if showsResolved || showsCoordination {
                Button {
                    Haptics.light()
                    withAnimation(ConduitMotion.response) {
                        showsResolved = false
                        showsCoordination = false
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.conduitAccent)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Back"))
            } else {
                ProfileAvatarView(
                    profile: profile,
                    displayName: botName,
                    url: farDashboardID.map { appState.farAvatarURL(for: profile, on: $0) }
                        ?? appState.profileAvatarURL(for: profile),
                    size: 36
                )
                .background(BotFaceShape().fill(Color.conduitAccent.opacity(0.14)))
                .clipShape(BotFaceShape())
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(showsResolved ? AppLocalization.string("Resolved")
                     : showsCoordination ? AppLocalization.string("Coordination", table: .bots)
                     : AppLocalization.string("\(botName)’s work", table: .bots))
                    .scaledFont(.headline)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if !showsResolved, !showsCoordination, let text = work.snapshot(profile)?.stripText {
                    Text(text)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button {
                Haptics.light()
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalization.string("Close"))
        }
        .padding(.leading, 20)
        .padding(.trailing, 14)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private func countChip(_ title: String, _ count: Int, tint: Color) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .scaledFont(.caption.weight(.semibold))
            Text("\(count)")
                .scaledFont(.caption.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(count > 0 ? tint : Color.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(count > 0 ? tint.opacity(0.14) : Color.primary.opacity(0.06)))
        .foregroundStyle(count > 0 ? Color.primary : Color.secondary)
        .accessibilityElement(children: .combine)
    }

    private var openList: some View {
        List {
            if let snapshot = held ?? work.snapshot(profile) {
                // A question alone is something that needs them, and processes still run with no
                // workstream (a Bot Chat can start one itself): never "No work yet" above either.
                // Nor does a bot with nothing going hide how many it could start.
                if snapshot.items.isEmpty == false || snapshot.questionCount > 0 || snapshot.backgroundCount > 0 || freeText != nil {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            countChip(AppLocalization.string("Needs you"), snapshot.needsYouCount, tint: .orange)
                            countChip(AppLocalization.string("Working"), snapshot.workingCount, tint: .blue)
                            // Those that go on by themselves (Eric, 2026-12-26: never counted as working).
                            if snapshot.tellsWaits {
                                countChip(AppLocalization.string("Waiting", table: .bots), snapshot.waitingCount, tint: .secondary)
                            }
                            countChip(AppLocalization.string("Ready"), snapshot.readyCount, tint: .green)
                            // Processes the bot's chats left running (issue 4125): only while some run.
                            if snapshot.backgroundCount > 0 {
                                countChip(AppLocalization.string("Background"), snapshot.backgroundCount, tint: .purple)
                            }
                            // How many more it could start, by the count its plugin starts one by. Not work: no fill.
                            if let free = freeText {
                                Text(verbatim: free)
                                    .scaledFont(.caption.weight(.bold))
                                    .monospacedDigit()
                                    .contentTransition(.numericText())
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
                                    .accessibilityIdentifier("bot.work.free")
                            }
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 0, trailing: 16))
                } else if snapshot.resolvedCount == 0 {
                    // Off, it never will have any: Edit Bot > Work's own words for it.
                    Text(snapshot.isOn ? AppLocalization.string("No work yet")
                         : AppLocalization.string("\(botName) does everything in its Bot Chat itself. Work that’s already running carries on.", table: .bots))
                        .scaledFont(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                helperTip
                // What the Bot Chat asked and waits on comes first: it
                // holds the work up until the user answers.
                if let questions = snapshot.coordination?.openQuestions, !questions.isEmpty {
                    sectionHeader(AppLocalization.string("Asked you", table: .bots), symbol: "questionmark.bubble.fill", tint: .orange)
                    ForEach(questions) { question in
                        BotWorkQuestionCard(
                            question: question, profile: profile, farDashboardID: farDashboardID,
                            isActing: work.isActing(question.id, profile: profile),
                            onWhy: { whyItem = question }
                        )
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                    }
                }
                // One run of rows, headings and all: a card that finishes is
                // the same row in its new section, so it glides there.
                ForEach(Self.lines(snapshot, allRecent: showsAllRecent)) { line in
                    switch line {
                    case .heading(.pinned):
                        sectionHeader(AppLocalization.string("Pinned"), symbol: "pin.fill", tint: .orange)
                    case .heading(.active):
                        sectionHeader(AppLocalization.string("Active"), symbol: "bolt.fill", tint: .conduitAccent)
                    case .heading(.recent):
                        sectionHeader(AppLocalization.string("Recent"), symbol: "clock.fill", tint: .green)
                    case .card(let item):
                        row(item)
                    }
                }
                let recent = snapshot.recent
                if recent.count > Self.recentShown {
                    Button {
                        Haptics.light()
                        withAnimation(ConduitMotion.response) { showsAllRecent.toggle() }
                    } label: {
                        Text(showsAllRecent ? AppLocalization.string("Show less")
                             : AppLocalization.string("Show all \(String(recent.count))", table: .bots))
                            .scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.conduitAccent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 16))
                }
                if let done = snapshot.coordination?.items, !done.isEmpty {
                    Button {
                        Haptics.light()
                        withAnimation(ConduitMotion.response) { showsCoordination = true }
                    } label: {
                        HStack(spacing: 10) {
                            // Edit Bot > Work's mark for Coordination.
                            Image(systemName: "point.3.connected.trianglepath.dotted")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(AppLocalization.string("Coordination", table: .bots))
                                .scaledFont(.body.weight(.semibold))
                                .foregroundStyle(Color.primary)
                            Spacer(minLength: 4)
                            Text("\(done.count)")
                                .scaledFont(.subheadline)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            SettingsChevron()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .frame(minHeight: 50)
                        .settingsCard()
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: snapshot.resolvedCount > 0 ? 0 : 12,
                                              trailing: 16))
                    .accessibilityIdentifier("botWork.coordination")
                }
                if snapshot.resolvedCount > 0 {
                    Button {
                        Haptics.light()
                        withAnimation(ConduitMotion.response) { showsResolved = true }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text("Resolved")
                                .scaledFont(.body.weight(.semibold))
                                .foregroundStyle(Color.primary)
                            Spacer(minLength: 4)
                            Text("\(snapshot.resolvedCount)")
                                .scaledFont(.subheadline)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            SettingsChevron()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .frame(minHeight: 50)
                        .settingsCard()
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 12, trailing: 16))
                    .accessibilityIdentifier("botWork.resolved")
                }
            } else if work.couldNotRead(profile) {
                // Nothing kept and the read got nothing: said, with a way
                // to ask again, rather than a spinner that never ends.
                VStack(alignment: .leading, spacing: 10) {
                    Text(AppLocalization.string("Couldn't reach this bot's work. Try again in a moment."))
                        .scaledFont(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(AppLocalization.string("Try Again")) {
                        Haptics.light()
                        work.retryReading(profile)
                        Task {
                            await appState.runOnWorkDashboard(farDashboardID) {
                                await appState.refreshBotWork(profile: profile)
                            }
                        }
                    }
                    .buttonStyle(.settings)
                    .accessibilityIdentifier("botWork.retry")
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .reorderMotion((held ?? work.snapshot(profile)).map { Self.lines($0, allRecent: showsAllRecent).map(\.id) }, reduceMotion: reduceMotion)
    }

    /// What the Bot Chat did to keep the work in step over the last day,
    /// newest first; a row opens the lines behind it.
    private var coordinationList: some View {
        List {
            ForEach(work.snapshot(profile)?.coordination?.items ?? []) { item in
                Button {
                    Haptics.light()
                    whyItem = item
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: BotWorkWhySheet.symbol(item.kind))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.conduitAccent)
                            .frame(width: 24)
                            .padding(.top, 2)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(item.headline)
                                    .scaledFont(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(2)
                                Spacer(minLength: 4)
                                Text(item.at, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                                    .scaledFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(item.text)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .multilineTextAlignment(.leading)
                            if let state = item.stateText {
                                Text(state)
                                    .scaledFont(.caption.weight(.semibold))
                                    .foregroundStyle(item.state == "not_arrived" ? Color.orange : Color.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .settingsCard()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                .accessibilityIdentifier("botWork.coordination.\(item.id)")
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // The list went (Coordination turned off, a day passed): back to the work.
        .onChange(of: work.snapshot(profile)?.coordination?.items.isEmpty ?? true) { _, empty in
            if empty { showsCoordination = false }
        }
    }

    private var resolvedList: some View {
        List {
            let list = work.resolvedList(profile)
            ForEach(list?.items ?? []) { row($0) }
            if list?.isLoading ?? true {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if list?.failed == true {
                Text("Couldn't reach this bot's work. Try again in a moment.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if list?.items.isEmpty == true {
                Text("Nothing resolved yet")
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            // Also after a failed page, so it can be tried again.
            if list?.isLoading == false, list?.more == true {
                Button {
                    Task {
                        await appState.runOnWorkDashboard(farDashboardID) {
                            await appState.loadResolvedWork(profile: profile, more: true)
                        }
                    }
                } label: {
                    Text("Show more")
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.conduitAccent)
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .task(id: "\(farDashboardID?.uuidString ?? "")\u{1F}\(profile)\u{1F}\(targetIsConnected)") {
            await appState.runOnWorkDashboard(farDashboardID) {
                await appState.loadResolvedWork(profile: profile)
            }
        }
    }
}

/// A question the bot asked the user and waits on past its turn, from its
/// Bot Chat or any of its chats, at the top of the Work panel: what it asks,
/// and Approve or Decline or one of its choices, the user's own answer with
/// nothing typed, which reaches the chat that asked. A kept clarify question
/// with no choices is answered there in words. The card's words open what
/// was behind it.
private struct BotWorkQuestionCard: View {
    @EnvironmentObject private var appState: AppState
    let question: BotWorkCoordination.Item
    let profile: String
    var farDashboardID: UUID? = nil
    let isActing: Bool
    let onWhy: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var targetIsConnected: Bool {
        appState.workDashboardIsConnected(for: farDashboardID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                Haptics.light()
                onWhy()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(question.headline)
                            .scaledFont(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.conduitAttention)
                        Spacer(minLength: 4)
                        Text(question.at, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                            .scaledFont(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    if !question.title.isEmpty {
                        Text(question.title)
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Text(BotWorkLook.rendered(question.text))
                        .scaledFont(.footnote)
                        .foregroundStyle(Color.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(AppLocalization.string("Shows what was behind it", table: .bots))
            if let state = question.goingAhead ? question.stateText : nil {
                Text(state)
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            if question.answersInWords && !question.canAnswerInOwnWords {
                Text(AppLocalization.string("Answer it in its chat, in your own words.", table: .bots))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            } else if !question.answersInWords {
                BotQuestionAnswerButtons(question: question) { given in
                    Task {
                        await appState.runOnWorkDashboard(farDashboardID) {
                            await appState.answerBotQuestion(question, profile: profile, with: given)
                        }
                    }
                }
                .disabled(isActing || !targetIsConnected)
            }
            if question.canAnswerInOwnWords {
                BotQuestionOwnWordsField(question: question, disabled: isActing || !targetIsConnected) { text in
                    var sent = false
                    await appState.runOnWorkDashboard(farDashboardID) {
                        sent = await appState.answerBotQuestion(question, profile: profile, with: .words(text))
                    }
                    return sent
                }
            }
            if question.canDismiss {
                BotQuestionDismissButton {
                    Task {
                        await appState.runOnWorkDashboard(farDashboardID) {
                            await appState.answerBotQuestion(question, profile: profile, with: .dismiss)
                        }
                    }
                }
                .disabled(isActing || !targetIsConnected)
            }
        }
        .padding(14)
        // A "Needs you" card's orange: it waits on the user as one does.
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.orange.opacity(0.09)))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.orange.opacity(0.32), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("botWork.question.\(question.id)")
    }
}

/// Dismiss under a question's answers: takes it off the user's list with no
/// answer, and the bot is told it was dismissed, never a pick (plugin
/// 0.195.0+, issue 3105). Before it, the only way to clear a question was to
/// answer it, which fed the bot a made-up answer.
struct BotQuestionDismissButton: View {
    let dismiss: () -> Void

    var body: some View {
        Button {
            Haptics.light()
            dismiss()
        } label: {
            Text(AppLocalization.string("Dismiss question", table: .bots))
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(AppLocalization.string("Takes it off your list without answering", table: .bots)))
    }
}

/// The user's own answer on a question's card, past its choices or its yes
/// or no, like the "Other" of Hermes' clarify (plugin 0.306.0+, issue
/// 4965): Other… opens a field, and what they write is sent as their
/// answer; the bot is told they picked none of what it offered. A question
/// with nothing to tap (a kept clarify with no choices) shows the field at
/// once.
struct BotQuestionOwnWordsField: View {
    let question: BotWorkCoordination.Item
    let disabled: Bool
    /// Sends the words; true when the plugin took them.
    let send: (String) async -> Bool
    @State private var open = false
    @State private var text = ""
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        if open || question.answersInWords {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(AppLocalization.string("Your answer…", table: .bots), text: $text, axis: .vertical)
                    .scaledFont(.body)
                    .lineLimit(1...6)
                    .padding(.vertical, 6)
                    .focused($focused)
                    .disabled(disabled)
                Button {
                    let words = trimmed
                    guard !words.isEmpty else { return }
                    Haptics.light()
                    Task {
                        if await send(words) {
                            text = ""
                            open = false
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.85))
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(Color.orange))
                        // A 44 pt tap area around the 32 pt circle.
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(disabled || trimmed.isEmpty)
                .accessibilityLabel(AppLocalization.string("Send your answer", table: .bots))
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
            .onAppear { if open { focused = true } }
            .accessibilityIdentifier("botWork.question.words.\(question.id)")
        } else {
            Button {
                Haptics.light()
                open = true
            } label: {
                Text(AppLocalization.string("Other…", table: .bots))
                    .scaledFont(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.horizontal, 8)
                    .foregroundStyle(Color.primary)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.primary.opacity(0.08)))
                    .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .accessibilityHint(Text(AppLocalization.string("Answer in your own words", table: .bots)))
            .accessibilityIdentifier("botWork.question.other.\(question.id)")
        }
    }
}

/// A question's answers on its card: Approve and Decline for a yes or no,
/// else one button per choice, the recommended one filled (plugin
/// 0.189.0+). Only the Work panel draws them: Needs you rows open the chat.
struct BotQuestionAnswerButtons: View {
    let question: BotWorkCoordination.Item
    let answer: (BotQuestionAnswer) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if question.choices.isEmpty {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                button(AppLocalization.string("Approve"), filled: true, given: .approve)
                button(AppLocalization.string("Decline"), filled: false, given: .decline)
            }
        } else {
            // Two short choices side by side; more, or long ones, one under another.
            let sideBySide = question.choices.count == 2 && !dynamicTypeSize.isAccessibilitySize
                && question.choices.allSatisfy { $0.count <= 18 }
            let layout = sideBySide ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
            layout {
                ForEach(question.choices, id: \.self) { choice in
                    button(choice, filled: choice == question.recommended, given: .choice(choice),
                           recommended: choice == question.recommended)
                }
            }
        }
    }

    private func button(_ title: String, filled: Bool, given: BotQuestionAnswer, recommended: Bool = false) -> some View {
        Button {
            Haptics.light()
            answer(given)
        } label: {
            Text(title)
                .scaledFont(.subheadline.weight(.semibold))
                // All of a choice shows: two that start alike differ at the end.
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.horizontal, 8)
                .foregroundStyle(filled ? Color.black.opacity(0.85) : Color.primary)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(filled ? Color.orange : Color.primary.opacity(0.08))
                )
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityHint(recommended ? Text(AppLocalization.string("Recommended")) : Text(""))
    }
}

/// Why the Bot Chat did one thing to keep its work in step: what it was,
/// how far it got, and the ledger's lines behind it, each with who said it.
struct BotWorkWhySheet: View {
    let item: BotWorkCoordination.Item
    let botName: String
    @Environment(\.dismiss) private var dismiss

    static func symbol(_ kind: BotWorkCoordination.Item.Kind) -> String {
        switch kind {
        case .flag: return "eye"
        case .sent: return "paperplane"
        case .proposal: return "questionmark.bubble"
        case .passed: return "arrow.turn.up.right"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        if !item.title.isEmpty {
                            Text(item.title)
                                .scaledFont(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Text(item.text)
                            .scaledFont(.body)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            if let state = item.stateText {
                                Text(state)
                                    .scaledFont(.caption.weight(.semibold))
                            }
                            Text(item.at, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                                .scaledFont(.caption)
                        }
                        .foregroundStyle(.secondary)
                        if let passedBy = item.passedBy {
                            Text(passedBy)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !item.answer.isEmpty {
                            Text(item.answer)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .settingsCard()
                    if !item.why.isEmpty {
                        SettingsSectionHeader(title: AppLocalization.string("What was behind it", table: .bots),
                                              symbol: "list.bullet.rectangle", tint: .conduitAccent)
                        if let caption = item.whyCaption(botName: botName) {
                            Text(caption)
                                .scaledFont(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(item.why) { line in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(line.saidBy)
                                        .scaledFont(.caption.weight(.semibold))
                                    Spacer(minLength: 4)
                                    Text(line.at, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                                        .scaledFont(.caption)
                                }
                                .foregroundStyle(.secondary)
                                Text(line.text)
                                    .scaledFont(.footnote)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .settingsCard()
                        }
                    }
                }
                .padding(16)
            }
            .background(SettingsBackdrop().ignoresSafeArea())
            .navigationTitle(item.headline)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
        }
        .foldAwareDetents([.medium, .large])
        .accessibilityIdentifier("botWork.why")
    }
}

/// A work row's mark: its state's symbol in its tint, filled orange
/// while it waits on the user. On the Work panel's rows and Bots Home's.
struct BotWorkMark: View {
    let item: BotWorkItem
    /// False while the screen holding it is hidden but kept (Bots Home
    /// under a pushed chat): its orb draws its still frame then.
    var moving = true
    @Environment(\.v2Shell) private var shell

    var body: some View {
        let tint = BotWorkLook.tint(item)
        ZStack {
            Circle()
                .fill(item.needsYou ? Color.orange : tint.opacity(0.16))
            if BotWorkLook.drawsOrb(item) {
                // A kept tab not showing holds the orb still, as Bots Home's pills do.
                ConduitOrb(state: .working, displaySize: 18, moving: moving && shell.isTabActive)
            } else {
                Image(systemName: BotWorkLook.symbol(item))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(item.needsYou ? Color.black.opacity(0.85) : tint)
            }
        }
        .frame(width: 30, height: 30)
        .accessibilityHidden(true)
    }
}

/// A work line's small mark beside its words: the working orb while the
/// work runs, else its state's symbol in its tint. The orb keeps to the
/// text's size and holds still under Reduce Motion (ConduitOrb).
struct BotWorkGlyph: View {
    let item: BotWorkItem
    @ScaledMetric private var orbSize: Double
    @Environment(\.v2Shell) private var shell

    init(item: BotWorkItem, orbSize: Double, relativeTo style: Font.TextStyle) {
        self.item = item
        _orbSize = ScaledMetric(wrappedValue: orbSize, relativeTo: style)
    }

    var body: some View {
        Group {
            if BotWorkLook.drawsOrb(item) {
                ConduitOrb(state: .working, displaySize: orbSize, moving: shell.isTabActive)
                    .frame(width: orbSize, height: orbSize)
            } else {
                Image(systemName: BotWorkLook.symbol(item))
                    .foregroundStyle(BotWorkLook.tint(item))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Where a piece of work stands, as a chip at the end of its card's top
/// line: filled orange while it needs the user, else tinted with its color.
struct BotWorkStatusChip: View {
    let item: BotWorkItem

    var body: some View {
        let tint = BotWorkLook.tint(item)
        let needs = item.needsYou
        HStack(spacing: 5) {
            if tint != .secondary {
                Circle().fill(needs ? Color.black.opacity(0.85) : tint).frame(width: 6, height: 6)
            }
            Text(item.statusText)
                .scaledFont(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(needs ? Color.black.opacity(0.85) : (tint == .secondary ? Color.secondary : tint))
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(Capsule().fill(needs ? Color.orange : tint.opacity(tint == .secondary ? 0.12 : 0.15)))
        // A long status ("Waiting on" a bot) truncates rather than pushing
        // the card's top line past its edge; the chip still yields last.
        .layoutPriority(1)
        .accessibilityLabel(item.statusText)
    }
}

/// One piece of work as a card: its mark, title and where it is, its last
/// result, and its checklist and actions once opened.
private struct BotWorkRow: View {
    @EnvironmentObject private var appState: AppState
    let work: BotWorkStore
    let item: BotWorkItem
    let profile: String
    var farDashboardID: UUID? = nil
    let isActing: Bool
    @Binding var expanded: Bool
    @Binding var reply: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var willOpen: (() -> Void)? = nil
    /// Opens its workstream's chat where the panel opens it (beside its
    /// Bot Chat, or in the chat's own column); `willOpen` runs first.
    var open: (() -> Void)? = nil
    @State private var screenTarget: BotScreenTarget?
    /// Counts the replies sent from here, and whether the last one shows as
    /// sent for a moment.
    @State private var sends = 0
    @State private var showsSent = false
    /// The reply field is on screen, so what became of it is read out.
    @State private var isShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tint: Color { BotWorkLook.tint(item) }

    private var botName: String {
        appState.workBotDisplayName(profile: profile, work: work, farDashboardID: farDashboardID)
    }

    private var targetIsConnected: Bool {
        appState.workDashboardIsConnected(for: farDashboardID)
    }

    /// Waiting on the user with nothing to answer on the card itself (no
    /// approval read, no screen ask): its chat is where they answer, so the
    /// way there shows without opening the card.
    private var offersChatClosed: Bool {
        item.needsYou && item.approval == nil && item.screenAsk.isEmpty
            && item.kind == .workstream && !item.sessionID.isEmpty
    }

    /// The line under the title (BotWorkLook.subtitle).
    private var subtitle: String { BotWorkLook.subtitle(item, botName: botName) }

    /// A workstream with a chat opens it on one tap (Eric 2026-11-21); the
    /// chevron beside it opens the card in place. Other work opens in place.
    private var tapOpensChat: Bool { item.kind == .workstream && !item.sessionID.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 4) {
                Button {
                    Haptics.light()
                    if tapOpensChat {
                        openChat()
                    } else {
                        withAnimation(ConduitMotion.response) { expanded.toggle() }
                    }
                } label: {
                    summary
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityValue(tapOpensChat ? String() : expanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))
                .accessibilityHint(tapOpensChat ? AppLocalization.string("Open \(item.ref)’s chat", table: .bots)
                                   : expanded ? AppLocalization.string("Shows less") : AppLocalization.string("Shows more"))
                if tapOpensChat {
                    Button {
                        Haptics.light()
                        withAnimation(ConduitMotion.response) { expanded.toggle() }
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .scaledFont(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            // A 44 pt target without widening the card's top line.
                            .contentShape(Rectangle().inset(by: -8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AppLocalization.string("Details"))
                    .accessibilityValue(expanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))
                    .accessibilityIdentifier("botWork.details.\(item.ref)")
                }
            }
            if item.status == "needs_you", !item.isClosed, item.kind == .workstream, !item.sessionID.isEmpty {
                // Its approval, answered here or in its chat.
                WorkstreamApprovalBox(item: item, profile: profile, farDashboardID: farDashboardID, isActing: isActing)
            }
            if item.retryNoticeID != nil {
                retryNoticeBox
            }
            if !item.isClosed, item.kind == .workstream, !item.screenAsk.isEmpty || !item.screen.isEmpty {
                screenBox
            }
            if !expanded, offersChatClosed {
                openChatButton
            }
            if expanded {
                // At the top, where it shows without scrolling past a long
                // checklist (Eric 2026-11-04).
                if item.kind == .workstream, !item.sessionID.isEmpty {
                    openChatButton
                }
                if listedRoom != nil {
                    openRoomButton
                }
                if !item.branch.isEmpty {
                    branchLine
                }
                if !item.checklist.isEmpty {
                    checklist
                }
                actions
            }
            if let filing = item.filing {
                fileButton(filing)
            }
        }
        .padding(14)
        // Settings' card, or orange while it needs the user.
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(item.needsYou ? Color.orange.opacity(0.09) : Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(item.needsYou ? Color.orange.opacity(0.32) : Color.primary.opacity(0.07),
                              lineWidth: item.needsYou ? 1 : 0.5)
        )
        .accessibilityIdentifier("botWork.row.\(item.ref)")
        .sheet(item: $screenTarget) { target in
            BotScreenSheet(target: target)
                .environmentObject(appState)
        }
    }

    /// The bot's screen as this workstream uses it: driving it now, waiting
    /// for it, or waiting on the user to do something there (a sign-in, a
    /// CAPTCHA), with the screen a tap away and Continue once it's done.
    private var screenBox: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(item.screen == "controlling" ? AppLocalization.string("Using the bot's screen now", table: .bots)
                     : item.screen == "waiting" ? AppLocalization.string("Waiting for the bot's screen", table: .bots)
                     : AppLocalization.string("Needs you on the bot's screen", table: .bots))
                    .scaledFont(.footnote.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "display")
            }
            .foregroundStyle(item.screenAsk.isEmpty ? Color.secondary : Color.orange)
            HStack(spacing: 8) {
                BotScreenButton(support: appState.botScreenSupport(for: farDashboardID), profile: profile, open: {
                    Haptics.light()
                    screenTarget = BotScreenTarget(profile: profile,
                                                   botName: botName,
                                                   dashboardID: farDashboardID)
                })
                .buttonStyle(.settings)
                if !item.screenAsk.isEmpty, item.actions.contains(.send) {
                    Button {
                        Haptics.light()
                        Task {
                            await appState.runOnWorkDashboard(farDashboardID) {
                                await appState.actOnWorkstream(item, profile: profile, action: .send,
                                                               text: AppLocalization.string("I did it on the screen. Carry on.", table: .bots))
                            }
                        }
                    } label: {
                        Text(AppLocalization.string("Done, Carry On", table: .bots))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.settingsPrimary)
                    .disabled(isActing || !targetIsConnected)
                }
            }
        }
        .accessibilityIdentifier("botWork.screen.\(item.ref)")
    }

    /// Its report is saved, but the Bot Chat refused the notice of it.
    private var retryNoticeBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(AppLocalization.string("Access to the Bot Chat was denied. Once it’s back, send the notice again. The work won’t run again.", table: .bots))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Haptics.light()
                Task {
                    await appState.runOnWorkDashboard(farDashboardID) {
                        await appState.actOnWorkstream(item, profile: profile, action: .retryNotification)
                    }
                }
            } label: {
                Text(AppLocalization.string("Retry notification", table: .bots))
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.settings)
            .disabled(isActing || !targetIsConnected)
            // Whose notice it sends: several cards can have one.
            .accessibilityLabel(Text(verbatim: "\(AppLocalization.string("Retry notification", table: .bots)), \(item.ref) \(item.shownTitle)"))
            .accessibilityIdentifier("botWork.retryNotice.\(item.ref)")
        }
    }

    private var summary: some View {
        HStack(alignment: .top, spacing: 12) {
            BotWorkMark(item: item)
            VStack(alignment: .leading, spacing: 3) {
                // The ref, when, and the status chip at the end (Eric
                // 2026-11-20: status at a glance); the title under them.
                HStack(alignment: .center, spacing: 6) {
                    Text(item.ref)
                        .scaledFont(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(item.closedAt ?? item.updatedAt, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                        .scaledFont(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    if item.isLeftAlone {
                        Image(systemName: "hand.raised.fill")
                            .scaledFont(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(AppLocalization.string("\(botName) kept out", table: .bots))
                    }
                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .scaledFont(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityLabel(AppLocalization.string("Pinned"))
                    }
                    Spacer(minLength: 4)
                    BotWorkStatusChip(item: item)
                }
                Text(item.shownTitle)
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(expanded ? nil : 2)
                if tapOpensChat && item.hasUnconfirmedReport {
                    Text(AppLocalization.string("Report saved. Open this chat to review it.", table: .bots))
                        .scaledFont(.footnote)
                        .foregroundStyle(Color.secondary)
                }
                // The chip says where it stands; the line says more only when there is
                // more, or when the card is opened, where a chip cut short reads whole.
                if expanded || subtitle != item.statusText {
                    Text(subtitle)
                        .scaledFont(.footnote)
                        .foregroundStyle(item.needsYou ? Color.orange : Color.secondary)
                        .lineLimit(expanded ? nil : 1)
                        // The chip already says it to VoiceOver; once is enough.
                        .accessibilityHidden(subtitle == item.statusText)
                }
                if !item.call.isEmpty {
                    fromCallLine
                }
                if !item.room.isEmpty {
                    fromRoomLine
                }
                if item.model != nil {
                    modelLine
                }
                if item.processCount > 0 {
                    // Its chat's background work line lists them, a tap away.
                    Label(AppLocalization.string("\(item.processCount) background processes running", table: .bots),
                          systemImage: "terminal")
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !item.result.isEmpty {
                    Text(BotWorkLook.rendered(item.result))
                        .scaledFont(.footnote)
                        .foregroundStyle(Color.primary.opacity(0.85))
                        .lineLimit(expanded ? 12 : 2)
                        .padding(.top, 1)
                } else if item.kind != .workstream, !item.goal.isEmpty {
                    Text(BotWorkLook.rendered(item.goal))
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(expanded ? 8 : 2)
                }
                if !expanded, !item.checklist.isEmpty, !item.isClosed {
                    progressBar
                        .padding(.top, 4)
                }
            }
        }
        .contentShape(Rectangle())
    }

    /// A voice call's job: the call tells the user what it found.
    private var fromCallLine: some View {
        Label(item.call == "watch" ? AppLocalization.string("From a Watch call", table: .bots)
                  : AppLocalization.string("From a voice call", table: .bots),
              systemImage: item.call == "watch" ? "applewatch" : "waveform")
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Work a bot started from a group room: what it reports is posted
    /// back there, so the line names the room, by its name when Hermes
    /// lists it.
    private var fromRoomLine: some View {
        Label(roomName.map { AppLocalization.string("From the group chat “\($0)”", table: .bots) }
                  ?? AppLocalization.string("From a group chat", table: .bots),
              systemImage: "person.3")
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The model the bot named for this one workstream, as the user's
    /// words asked (issue 2788): shown so a start off the Workstream Model
    /// is never silent. The catalog's names, as Edit Bot > Work's row.
    @ViewBuilder
    private var modelLine: some View {
        if let picked = item.model {
            let (providers, visibility) = appState.readOnWorkDashboard(farDashboardID, unreachable: ([], ModelVisibility())) {
                (appState.keptModelProviders(inProfile: profile), appState.modelVisibility)
            }
            let lines = ModelChooserLinkRow.lines(
                pick: ModelChooserPick(provider: picked.provider, model: picked.model),
                providers: providers,
                defaultTitle: picked.model,
                reasoning: picked.reasoningEffort.isEmpty ? nil : ReasoningEffortLevel.displayTitle(for: picked.reasoningEffort),
                hiding: visibility
            )
            let named = [lines.value, lines.detail].compactMap { $0 }.joined(separator: " · ")
            Label(AppLocalization.string("Runs on \(named)", table: .bots), systemImage: "cpu")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("botWork.model.\(item.ref)")
        }
    }

    private var roomName: String? {
        let name = listedRoom?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    /// The room as the rooms list shows it (kept from last time until Hermes
    /// lists them); a disbanded one never opens, so it's left out.
    private var listedRoom: GroupRoom? {
        guard !item.room.isEmpty else { return nil }
        let rooms: [GroupRoom]
        if let farDashboardID {
            let kept = appState.readOnWorkDashboard(farDashboardID, unreachable: []) { appState.shownGroupRooms }
            rooms = !kept.isEmpty ? kept : (appState.combinedDashboardRooms[farDashboardID]?.rooms ?? [])
        } else {
            rooms = appState.shownGroupRooms
        }
        return rooms.first(where: { $0.roomID == item.room && $0.disbandedAt == nil })
    }

    /// Opens the room it reports to, which Hermes still lists.
    private var openRoomButton: some View {
        Button {
            guard let room = listedRoom else { return }
            Haptics.light()
            willOpen?()
            Task {
                if let farDashboardID {
                    await appState.openCombinedRoom(CombinedRoomTile(dashboardID: farDashboardID, kind: .hosted(room)))
                } else {
                    await appState.openGroupRoom(room)
                }
            }
        } label: {
            Label(AppLocalization.string("Open the group chat", table: .bots), systemImage: "person.3")
                .frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.settings)
        .accessibilityIdentifier("botWork.openRoom.\(item.ref)")
    }

    /// The branch its own worktree is on, to merge once it's done. The
    /// whole name wraps, at any text size; Copy Branch copies it.
    private var branchLine: some View {
        Label {
            Text(verbatim: item.branch)
                .scaledFont(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "arrow.triangle.branch")
                .scaledFont(.footnote)
                .foregroundStyle(tint)
        }
        .contextMenu {
            Button { copyBranch() } label: {
                Label(AppLocalization.string("Copy Branch", table: .bots), systemImage: "doc.on.doc")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppLocalization.string("Branch \(item.branch)", table: .bots))
        .accessibilityAction(named: AppLocalization.string("Copy Branch", table: .bots)) { copyBranch() }
    }

    private func copyBranch() {
        UIPasteboard.general.string = item.branch
        Haptics.light()
    }

    /// How far its checklist is: a bar and "1 of 3".
    private var progressBar: some View {
        let total = max(1, item.checklist.count)
        return HStack(spacing: 8) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill(tint)
                        .frame(width: proxy.size.width * CGFloat(item.doneCount) / CGFloat(total))
                }
            }
            .frame(height: 4)
            Text(AppLocalization.string("\(String(item.doneCount)) of \(String(item.checklist.count))"))
                .scaledFont(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppLocalization.string("\(String(item.doneCount)) of \(String(item.checklist.count))"))
    }

    /// Drawn as a chat's Tasks plan is (PlanItemRow), so a checklist reads
    /// the same here and in the workstream's chat.
    private var checklist: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(item.checklistPlan?.items ?? []) { line in
                PlanItemRow(item: line, depth: 0)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.05)))
    }

    @ViewBuilder private var actions: some View {
        if item.kind == .workstream {
            let controls: [BotWorkItem.Action] = [.check, .continue, .stop].filter { item.actions.contains($0) }
            if !controls.isEmpty {
                // Side by side while every label fits on one line, each
                // button as wide as its label needs ("Check first" was cut
                // when they split the row equally); stacked otherwise, and
                // always at accessibility Text Sizes.
                let buttons = ForEach(controls, id: \.self) { action in
                    controlButton(action, prominent: action == controls.first && action != .stop)
                }
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(spacing: 8) { buttons }
                    } else {
                        FittedRowOrStack(spacing: 8) { buttons }
                    }
                }
                .disabled(isActing || !targetIsConnected)
            }
            if item.actions.contains(.send) {
                replyField
            }
            // Also on the card, not only its long press: who coordinates it.
            if let handOver = [BotWorkItem.Action.leaveAlone, .coordinate].first(where: { item.manage.contains($0) }) {
                // Its label says who is kept out, and the line under it what
                // that means (Eric 2026-11-21: "Leave Alone" was vague).
                VStack(spacing: 4) {
                    Button {
                        Haptics.light()
                        Task {
                            await appState.runOnWorkDashboard(farDashboardID) {
                                await appState.actOnWorkstream(item, profile: profile, action: handOver)
                            }
                        }
                    } label: {
                        Label(handOver == .leaveAlone ? AppLocalization.string("Keep \(botName) out of this", table: .bots)
                                  : AppLocalization.string("Let \(botName) coordinate this", table: .bots),
                              systemImage: handOver == .leaveAlone ? "hand.raised" : "point.3.connected.trianglepath.dotted")
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.settings)
                    .disabled(isActing || !targetIsConnected)
                    .accessibilityIdentifier("botWork.handOver.\(item.ref)")
                    .accessibilityHint(handOverCaption(handOver))
                    Text(handOverCaption(handOver))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    /// Puts it away, or takes it back: on the card itself, in one tap, as
    /// the swipe and the long press do. No turn runs and no work stops.
    private func fileButton(_ filing: BotWorkItem.Action) -> some View {
        Button {
            Haptics.light()
            Task {
                await appState.runOnWorkDashboard(farDashboardID) {
                    await appState.actOnWorkstream(item, profile: profile, action: filing)
                }
            }
        } label: {
            Label(filing == .resolve ? AppLocalization.string("Mark as resolved", table: .bots)
                      : AppLocalization.string("Reopen", table: .bots),
                  systemImage: filing == .resolve ? "checkmark.circle" : "arrow.uturn.backward.circle")
        }
        .buttonStyle(.settings)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .disabled(isActing || !targetIsConnected)
        .accessibilityIdentifier("botWork.file.\(item.ref)")
    }

    private func handOverCaption(_ handOver: BotWorkItem.Action) -> String {
        handOver == .leaveAlone ? AppLocalization.string("\(botName) won’t message or stop it. You still can.", table: .bots)
            : AppLocalization.string("\(botName) can message or stop it again.", table: .bots)
    }

    private func openChat() {
        if let open {
            open()
        } else {
            willOpen?()
            appState.openWorkstream(item, profile: profile, in: farDashboardID)
        }
    }

    /// Its chat, as a button at the top of the opened row.
    private var openChatButton: some View {
        Button {
            Haptics.light()
            openChat()
        } label: {
            Label(AppLocalization.string("Open \(item.ref)’s chat", table: .bots), systemImage: "bubble.left.and.bubble.right")
                .frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.settings)
        .accessibilityIdentifier("botWork.open.\(item.ref)")
    }

    private func controlButton(_ action: BotWorkItem.Action, prominent: Bool) -> some View {
        let title: String = {
            switch action {
            case .check: return AppLocalization.string("Check first", table: .bots)
            case .continue: return AppLocalization.string("Continue")
            default: return AppLocalization.string("Stop")
            }
        }()
        let act: () -> Void = {
            Haptics.light()
            Task {
                await appState.runOnWorkDashboard(farDashboardID) {
                    await appState.actOnWorkstream(item, profile: profile, action: action)
                }
            }
        }
        let text = Text(title)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .frame(maxWidth: .infinity)
        // Settings' buttons; Stop the same capsule in red.
        return Button(action: act) { text }
            .buttonStyle(action == .stop ? SettingsButtonStyle.settingsDestructive
                         : prominent ? SettingsButtonStyle.settingsPrimary : SettingsButtonStyle.settings)
    }

    /// Not the field's own task: folding the card away and opening it again
    /// would show an old reply as sent once more.
    private func confirmSent() {
        sends += 1
        let send = sends
        withAnimation(reduceMotion ? nil : ConduitMotion.settle) { showsSent = true }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            // Another reply went meanwhile: it has its own moment.
            guard sends == send else { return }
            withAnimation(reduceMotion ? nil : ConduitMotion.settle) { showsSent = false }
        }
    }

    private var replyField: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(showsSent ? AppLocalization.string("Sent") : AppLocalization.string("Reply to \(item.ref)…", table: .bots),
                      text: $reply, axis: .vertical)
                .scaledFont(.body)
                .lineLimit(2...6)
                .padding(.vertical, 6)
                // Whose field it is, also while it reads Sent.
                .accessibilityLabel(AppLocalization.string("Reply to \(item.ref)…", table: .bots))
            Button {
                let draft = reply
                let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                Task {
                    var sent = false
                    await appState.runOnWorkDashboard(farDashboardID) {
                        sent = await appState.actOnWorkstream(item, profile: profile, action: .send, text: text)
                    }
                    if sent {
                        // Words typed while it was on its way are the next reply.
                        if reply == draft { reply = "" }
                        confirmSent()
                        if isShown {
                            UIAccessibility.post(notification: .announcement,
                                                 argument: "\(item.ref): \(AppLocalization.string("Sent"))")
                        }
                    }
                }
            } label: {
                let isSent = showsSent && reply.isEmpty
                Image(systemName: isSent ? "checkmark" : "arrow.up")
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(isSent ? Color.white : Color.black.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(isSent ? Color.green : Color.conduitAccent))
            }
            .buttonStyle(.plain)
            .padding(.bottom, 4)
            .disabled(isActing || !targetIsConnected
                      || reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel(AppLocalization.string("Send to \(item.ref)", table: .bots))
        }
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.primary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
    }
}

/// Over a workstream's own chat when a restart cut it off: Continue or
/// Check first, and what the plugin said when a tap here or the
/// composer's Stop did nothing. A running or waiting workstream shows no
/// bar: the composer's Stop stops it, and its approval card is in the chat.
struct WorkstreamBar: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var work: BotWorkStore
    let profile: String
    let item: BotWorkItem
    var farDashboardID: UUID? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Only after a restart cut it off: a workstream the user stopped
    /// carries on from the Work panel or a reply in its chat.
    private var controls: [BotWorkItem.Action] {
        guard item.status == "interrupted" else { return [] }
        return [.check, .continue].filter { item.actions.contains($0) }
    }

    private var targetIsConnected: Bool {
        appState.workDashboardIsConnected(for: farDashboardID)
    }

    var body: some View {
        // A stack, not a Group, so the read runs while nothing shows. A
        // compact pill under the title, not a strip across the chat; no
        // room at all while neither it nor a refusal shows.
        let refusal = work.refusal(profile, ref: item.ref)
        VStack(spacing: 4) {
            if !controls.isEmpty {
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
                layout {
                    HStack(spacing: 6) {
                        BotWorkGlyph(item: item, orbSize: 14, relativeTo: .footnote)
                            .font(.system(size: 10, weight: .bold))
                        Text(item.needsYou ? AppLocalization.string("Needs you") : item.statusText)
                            .scaledFont(.footnote.weight(.semibold))
                            .foregroundStyle(item.needsYou ? Color.conduitAttention : Color.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        ForEach(controls, id: \.self) { action in
                            barButton(action)
                        }
                    }
                    .disabled(work.isActing(item.ref, profile: profile) || !targetIsConnected)
                }
                .padding(.leading, 14)
                .padding(.trailing, 6)
                .padding(.vertical, 5)
                .conduitGlassSurface(cornerRadius: 20)
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workstream.bar")
            }
            if let refusal {
                    Text(refusal)
                        .scaledFont(.footnote)
                        .foregroundStyle(Color.conduitAttention)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, controls.isEmpty && refusal == nil ? 0 : 4)
        .announcesError(refusal, key: work.refusalKey(profile, ref: item.ref), alreadyThere: true)
        .refreshesBotWork(profile: profile, farDashboardID: farDashboardID, readsAhead: true)
        .onDisappear { work.setRefusal(nil, profile: profile) }
    }

    private func barButton(_ action: BotWorkItem.Action) -> some View {
        let title: String = {
            switch action {
            case .check: return AppLocalization.string("Check first", table: .bots)
            case .continue: return AppLocalization.string("Continue")
            default: return AppLocalization.string("Stop")
            }
        }()
        let tint: Color = action == .stop ? .red : .conduitAccent
        return Button {
            Haptics.light()
            Task {
                await appState.runOnWorkDashboard(farDashboardID) {
                    await appState.actOnWorkstream(item, profile: profile, action: action)
                }
            }
        } label: {
            // A small capsule, with a full-size place to tap that doesn't
            // make the pill around it taller.
            Text(title)
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(tint.opacity(0.15)))
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .padding(.vertical, -8)
        }
        .buttonStyle(.plain)
    }
}

/// What shows over the open chat: the bar over one of a bot's workstreams
/// while it needs a tap. Watches the bots' work itself, so the chat screen
/// redraws only when this does.
struct BotWorkHeader: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var work: BotWorkStore
    var farDashboardID: UUID? = nil

    /// Reads for a bot's chat its list doesn't name yet, a few seconds
    /// apart: a workstream the bot just started shows in one of them.
    static let unmatchedReads = 4
    static let unmatchedInterval: UInt64 = 3_000_000_000

    var body: some View {
        if appState.chatBotChatProfile != nil {
            // Its work shows in the bar over the composer.
            EmptyView()
        } else if let workstream = appState.activeWorkstream {
            // One bar per workstream: another's refusal never shows on it.
            WorkstreamBar(work: work, profile: workstream.profile, item: workstream.item, farDashboardID: farDashboardID)
                .id("\(farDashboardID?.uuidString ?? "")\u{1F}\(workstream.profile)\u{1F}\(workstream.item.ref)")
        } else if let id = appState.activeSessionId, !id.isEmpty,
                  let profile = Optional(farDashboardID != nil ? appState.composerOwnerProfile : appState.activeProfile),
                  (farDashboardID.map { appState.farBotRoster(in: $0) } ?? appState.shownBotRoster)
                    .contains(where: { $0.name == profile }) {
            // A chat on a bot that its last list didn't name: a workstream
            // opened from a card, a link or a push before the list showed
            // it. Read it again a few times, so its title line shows once
            // it does.
            Color.clear
                .frame(height: 0)
                .task(id: "\(farDashboardID?.uuidString ?? "")\u{1F}\(profile)\u{1F}\(id)") {
                    // A workstream the list knows but doesn't show is a
                    // resolved one, opened from a card or a link: its
                    // Resolved page names it.
                    let knownWorkstream = appState.readOnWorkDashboard(farDashboardID, unreachable: false) {
                        appState.isWorkstreamSession(id)
                    }
                    if knownWorkstream {
                        await appState.runOnWorkDashboard(farDashboardID) {
                            await appState.loadResolvedWork(profile: profile)
                        }
                        return
                    }
                    for attempt in 0..<Self.unmatchedReads {
                        if attempt > 0 {
                            try? await Task.sleep(nanoseconds: Self.unmatchedInterval)
                        }
                        guard !Task.isCancelled else { return }
                        await appState.runOnWorkDashboard(farDashboardID) {
                            await appState.refreshBotWork(profile: profile)
                        }
                        if work.snapshot(profile)?.isOn == false { return }
                    }
                }
        }
    }
}

/// A workstream's brief in its chat: "Brief from Hermes", the task, and
/// the user's words it answers, folded to a few lines until tapped. What
/// the coordinator passed on after it reads "Hermes passes on".
struct WorkstreamBriefCard: View {
    let brief: WorkstreamBrief
    let timestamp: String
    /// Redraws the time when the App Language changes, past the row's gate.
    @ObservedObject var appLanguage = AppLanguageStore.shared
    /// The row's key in `disclosure`, so a rebuilt row stays open.
    let disclosureID: String
    /// The message it's in, where a row draws several cards.
    var rowID: String?
    @Environment(\.chatRowDisclosure) private var disclosure
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Nil until tapped here: a rebuilt row takes what the reader chose
    /// from `disclosure`.
    @State private var tapped: Bool?

    private var expanded: Bool {
        tapped ?? disclosure?.isExpanded(disclosureID, default: false) ?? false
    }

    var body: some View {
        Button {
            Haptics.selection()
            let opens = !expanded
            // Tells the scroller first, as every row that opens does.
            disclosure?.willToggle(disclosureID, row: rowID, to: opens)
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { tapped = opens }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(brief.isAnswer
                         ? AppLocalization.string("\(brief.bot) answered", table: .bots)
                         : brief.isFollowUp
                         ? AppLocalization.string("\(brief.bot) passes on", table: .bots)
                         : AppLocalization.string("Brief from \(brief.bot)", table: .bots))
                        .scaledFont(.caption.weight(.bold))
                        .textCase(.uppercase)
                        .foregroundStyle(Color.conduitAccent)
                    Spacer(minLength: 4)
                    Text(expanded ? AppLocalization.string("Show less") : AppLocalization.string("Show all"))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .scaledFont(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                // The task and the lines under it as one, as a cron report
                // does: opened, the text fades in where it lands, and the
                // folded preview and the lines under it don't slide through it.
                VStack(alignment: .leading, spacing: 6) {
                    if expanded {
                        MarkdownText(source: brief.task)
                            .scaledFont(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(BotWorkLook.rendered(brief.task))
                            .scaledFont(.subheadline)
                            .foregroundStyle(Color.primary)
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let words = brief.userWords {
                        Text(AppLocalization.string("For: “\(words)”", table: .bots))
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(expanded ? nil : 1)
                    }
                    if let time = MessageTimestampFormatter.displayString(for: timestamp) {
                        Text(time)
                            .scaledFont(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .id(expanded)
                .transition(.rowFoldSwap)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.conduitAccent.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.conduitAccent.opacity(0.18), lineWidth: 1)
            )
            // As it grows open, the text shows only inside the card.
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityValue(expanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))
        .accessibilityHint(expanded ? AppLocalization.string("Shows less") : AppLocalization.string("Shows more"))
        .accessibilityIdentifier("workstream.brief")
    }
}

/// Under a Bot Chat's "Started W3" card: where that workstream is now, as
/// the bot's last list says. Watches the bots' work itself, so the
/// transcript row redraws only when this does.
struct WorkStartStatusLine: View {
    @ObservedObject var work: BotWorkStore
    let profile: String
    let ref: String
    /// What the card said before the list named the workstream.
    var fallback: String?

    private var item: BotWorkItem? {
        work.snapshot(profile)?.items.first { $0.ref == ref }
            ?? work.resolvedList(profile)?.items.first { $0.ref == ref }
    }

    var body: some View {
        if let item {
            let detail = (item.doing ?? (item.result.isEmpty ? nil : String(BotWorkLook.rendered(item.result).characters)))?
                .replacingOccurrences(of: "\n", with: " ")
            HStack(spacing: 5) {
                BotWorkGlyph(item: item, orbSize: 14, relativeTo: .subheadline)
                    .scaledFont(.caption2.weight(.bold))
                Text(detail.map { "\(item.statusText) · \($0)" } ?? item.statusText)
                    .scaledFont(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else if let fallback {
            Text(fallback)
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

/// A link to a workstream in a Bot Chat reply, drawn as a card under it:
/// its mark, ref and task, where it is now, and a tap opens its chat.
struct BotWorkLinkCard: View {
    @ObservedObject var work: BotWorkStore
    let link: BotWorkLinks.Link
    let profile: String
    /// False in a chat kept beside the open one, where the card only reads.
    var opens = true
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.v2Shell) private var shell

    private var item: BotWorkItem? {
        work.snapshot(profile)?.items.first { $0.ref == link.ref }
            ?? work.resolvedList(profile)?.items.first { $0.ref == link.ref }
    }

    var body: some View {
        Group {
            if opens {
                Button(action: open) { card }
                    .buttonStyle(.plain)
                    .accessibilityHint(AppLocalization.string("Open \(link.ref)’s chat", table: .bots))
            } else {
                card.accessibilityElement(children: .combine)
            }
        }
        .accessibilityIdentifier("botWork.link.\(link.ref)")
    }

    private var card: some View {
        HStack(spacing: 12) {
            let item = item
            Group {
                if let item, BotWorkLook.drawsOrb(item) {
                    ConduitOrb(state: .working, displaySize: 18, moving: shell.isTabActive)
                } else {
                    Image(systemName: item.map(BotWorkLook.symbol) ?? "arrow.triangle.branch")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(item.map(BotWorkLook.tint) ?? .conduitAccent)
                }
            }
            .frame(width: 30, height: 30)
            .background((item.map(BotWorkLook.tint) ?? .conduitAccent).opacity(0.16), in: Circle())
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: link.ref)
                        .scaledFont(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(item?.shownTitle ?? AppLocalization.string("Open \(link.ref)’s chat", table: .bots))
                        .scaledFont(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                }
                WorkStartStatusLine(work: work, profile: profile, ref: link.ref)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.06)))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// A workstream's approval on its Work panel card: what it wants to run,
/// with Approve and Deny. Its chat keeps the same card, so either answers
/// it. Shows nothing while none can be read.
private struct WorkstreamApprovalBox: View {
    @EnvironmentObject private var appState: AppState
    let item: BotWorkItem
    let profile: String
    var farDashboardID: UUID? = nil
    let isActing: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var targetIsConnected: Bool {
        appState.workDashboardIsConnected(for: farDashboardID)
    }

    var body: some View {
        // The plugin reads it from Hermes with the list: only one Hermes
        // names by its request, which an answer reaches alone.
        if let approval = item.approval {
            VStack(alignment: .leading, spacing: 10) {
                if !approval.description.isEmpty {
                    // Drawn as the chat's card draws it, hidden characters shown.
                    Text(ApprovalDisplayText.revealingHidden(HermesApprovalText.description(approval.description)))
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(Color.primary)
                }
                if !approval.command.isEmpty {
                    // Whole, as written: Approve approves what it shows.
                    Text(ApprovalDisplayText.revealingHidden(HermesApprovalText.command(approval.command)))
                        .scaledFont(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(0.06)))
                }
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
                if !approval.isApprovable {
                    Text(AppLocalization.string("This card can’t show all of it. Approve it in its chat, or deny it here.", table: .bots))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                layout {
                    if approval.isApprovable {
                        answerButton(approval, AppLocalization.string("Approve"), approve: true)
                    }
                    answerButton(approval, AppLocalization.string("Deny"), approve: false)
                }
                .disabled(isActing || !targetIsConnected)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("botWork.approval.\(item.ref)")
        }
    }

    private func answerButton(_ approval: BotWorkItem.Approval, _ title: String, approve: Bool) -> some View {
        let prominent = approve
        return Button {
            Haptics.light()
            Task {
                await appState.runOnWorkDashboard(farDashboardID) {
                    await appState.answerWorkstreamApproval(approval, item: item, profile: profile, approve: approve)
                }
            }
        } label: {
            Text(title)
                .scaledFont(.subheadline.weight(.semibold))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(prominent ? Color.black.opacity(0.85) : Color.red)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(prominent ? Color.orange : Color.red.opacity(0.12))
                )
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        // Several cards each have the pair: VoiceOver names the workstream.
        .accessibilityLabel(Text(verbatim: "\(title), \(item.ref) \(item.shownTitle)"))
    }
}

/// Buttons in a row while all their labels fit on one line, each as wide
/// as its label plus an even share of the room left; one under another
/// otherwise. (An HStack of full-width buttons splits the row equally, so
/// the widest label, "Check first", was cut while the others had room.)
struct FittedRowOrStack: Layout {
    var spacing: CGFloat = 8

    private func ideals(_ subviews: Subviews) -> [CGFloat] {
        subviews.map { $0.sizeThatFits(.unspecified).width }
    }

    private func gaps(_ subviews: Subviews) -> CGFloat {
        spacing * CGFloat(max(subviews.count - 1, 0))
    }

    /// Each button's width in the row, or nil when they don't fit in one.
    private func rowWidths(_ width: CGFloat?, _ subviews: Subviews) -> [CGFloat]? {
        let ideal = ideals(subviews)
        guard let width else { return ideal }
        let room = width - gaps(subviews) - ideal.reduce(0, +)
        guard room >= 0, !subviews.isEmpty else { return nil }
        let extra = room / CGFloat(subviews.count)
        return ideal.map { $0 + extra }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        if let widths = rowWidths(proposal.width, subviews) {
            let height = zip(subviews, widths)
                .map { $0.sizeThatFits(ProposedViewSize(width: $1, height: nil)).height }.max() ?? 0
            return CGSize(width: proposal.width ?? widths.reduce(0, +) + gaps(subviews), height: height)
        }
        let width = proposal.width ?? 0
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        return CGSize(width: width, height: heights.reduce(0, +) + gaps(subviews))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        if let widths = rowWidths(bounds.width, subviews) {
            var x = bounds.minX
            for (subview, width) in zip(subviews, widths) {
                subview.place(at: CGPoint(x: x, y: bounds.minY),
                              proposal: ProposedViewSize(width: width, height: bounds.height))
                x += width + spacing
            }
        } else {
            var y = bounds.minY
            for subview in subviews {
                let height = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
                subview.place(at: CGPoint(x: bounds.minX, y: y),
                              proposal: ProposedViewSize(width: bounds.width, height: height))
                y += height + spacing
            }
        }
    }
}

/// A workstream's chat in its Bot Chat's Work panel, in the list's place
/// (issue 3771, mockup A): its rows live, a plain message box, Back to the
/// list and Open Chat (AppState+WorkBeside.swift). While its chat resumes,
/// its saved copy, or its title and a spinner under the same Back with none.
struct BotWorkBesideChat: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var work: BotWorkStore
    let shown: WorkBesideChat

    /// Its item as the list has it now.
    private var item: BotWorkItem { appState.workBesideItem(in: work) ?? shown.item }

    var body: some View {
        VStack(spacing: 0) {
            if let chat = appState.workBesideChat {
                V2BesideChatPane(chat: chat, inWorkPanel: true)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if appState.workBesideWaitsOnUser(in: work) { waitingLine }
                    }
            } else if let saved = appState.workBesideStandIn {
                V2BesideChatPane(chat: saved, inWorkPanel: true, standsInWhileOpening: true)
            } else {
                opening
            }
        }
        .accessibilityIdentifier("workBeside.chat")
    }

    /// It waits on the user: what it asks is answered from its chat, where
    /// its cards are.
    private var waitingLine: some View {
        Button {
            Haptics.light()
            appState.openWorkBesideInMainColumn()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.bubble.fill")
                    .foregroundStyle(Color.orange)
                Text(AppLocalization.string("Waiting on you. Open Chat to answer.", table: .bots))
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workBeside.waiting")
    }

    private var opening: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    Haptics.light()
                    appState.closeWorkBeside()
                } label: {
                    Image(systemName: "chevron.backward")
                        .scaledFont(.system(.body, weight: .semibold))
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.conduitAccent)
                .accessibilityLabel(AppLocalization.string("Back"))
                .accessibilityHint(AppLocalization.string("Goes back to the work list."))
                .accessibilityIdentifier("workBeside.back")
                Text(verbatim: item.shownTitle)
                    .scaledFont(.headline)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
            }
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .frame(height: 52)
            Spacer()
            ProgressView()
                .accessibilityLabel(AppLocalization.string("Loading…"))
            Spacer()
        }
        .background { SettingsBackdrop().ignoresSafeArea() }
    }
}
