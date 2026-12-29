//
//  V2PulsePage.swift
//  Conduit
//
//  The Pulse screen: what Pulse
//  brought up, as cards. A morning brief comes first with the cards it
//  brought, then what's new and what's still open, then Done and cleared,
//  folded. Each card links back to the chat it came from and takes a thumbs
//  up or down; a follow-up's thumbs down asks why, and a report card's too
//  once the plugin learns (asksPulseDownReason), and each answer changes
//  what Pulse does on the host (PulseFeed.swift). Swiping a card away is
//  Not now: off the list, nothing learned, with Undo. What Pulse learned is
//  listed, with the loudest each kind gets, and every lesson can be undone.
//  From 0.84.0 a card's Why? names the biggest part learning played, What
//  Pulse learned lists what learning holds with Reset and Start over, and
//  What Pulse left out lists what the reports didn't bring up, with Bring
//  it up. From 0.86.0 a thumbs down's Wrong time puts the card away as Not
//  now does, until a better time, and Not now's later today ends when the
//  night starts. From 0.90.0 a deadline Pulse memory kept from the
//  Shortcuts inbox has its own card, tinted orange, and Do it starts a new
//  chat for it. From 0.96.0 a card's Why? says what Pulse looked at before
//  writing it. From 0.98.0 an event or reminder Pulse would add is a
//  suggestion on its own card, with Add and Not now, then how it went, and
//  Undo once it's on the phone; this phone applies what it tapped without
//  its own change card. From 0.150.0 a card draws its pick under its words
//  (PulseLookViews), Ask leaves the pick's words in the composer, and the
//  morning brief is laid out from its parts.
//  Pulse's own chat, where its hidden turns run, isn't shown: the cards are
//  the way to answer it.
//

import SwiftUI
import UIKit

/// Pulse's feed read, mounted by the Chats, Bots and Places tabs, so the dot
/// and the chats' marks update wherever Pulse opens from. Only the tab that
/// shows runs it.
struct PulseFeedReader: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.v2Shell) private var shell

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            // While the Chats tab shows, every minute: new cards light the dot
            // and mark their messages in the chats. At once when the plugin
            // answers after a launch or a reconnect, so the feed names Pulse's
            // chat.
            .task(id: PulseRefreshKey(dashboard: appState.activeDashboardID,
                                      active: scenePhase == .active && shell.isTabActive,
                                      served: appState.notifierPlugin.reports(PulseClient.feedCapability),
                                      available: appState.readingPulseRuntime { appState.showsPulseScreen })) {
                guard scenePhase == .active, shell.isTabActive, appState.showsPulseScreen else { return }
                while !Task.isCancelled {
                    // The Pulse page, open over or beside the list, reads the
                    // feed every minute itself; a read of its that just landed
                    // stands for this one (issue 1728).
                    if appState.pulseFeedIsFresh(within: 50), let applied = appState.pulseFeedAppliedAt?.at {
                        // Wake a minute after that read, so the page closing
                        // meanwhile doesn't leave the feed two minutes old.
                        let wait = max(1, 60 - Date().timeIntervalSince(applied))
                        try? await Task.sleep(for: .seconds(wait))
                    } else {
                        await appState.refreshPulseFeed()
                        try? await Task.sleep(for: .seconds(60))
                    }
                }
            }
    }
}

private struct PulseRefreshKey: Hashable {
    let dashboard: UUID?
    let active: Bool
    let served: Bool
    let available: Bool
}

/// The mark under a message whose promise Pulse follows up: opens its card.
struct PulseMessageMark: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.conduitAccent)
                // The Pulse marker reserves its own 34 pt within the action row.
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(AppLocalization.string("Pulse follows this up", table: .pulse))
        .accessibilityHint(AppLocalization.string("Opens its card in Pulse", table: .pulse))
    }
}

/// Pulse, mounted the way the Chats list and Bots Home are: the shell's
/// own redraws skip it, and its page follows the gate's updates. `root`:
/// the tab's root (or the split list's); otherwise a pushed route.
struct V2PulsePageGate: View, Equatable {
    @IdentityEquatable var appState: AppState
    var root = true

    var body: some View {
        V2PulsePageHost(appState: appState, root: root) { V2PulsePage() }
    }
}

/// Holds AppState's changes back while the page isn't on screen
/// (`V2HeldPage`, audit 1722).
typealias V2PulsePageHost = V2HeldPage<V2PulsePage>

struct V2PulsePage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// AppState through the gate's updates (`V2PulsePageHost`): hidden or
    /// covered, the page doesn't redraw on its publishes.
    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.v2Shell) private var shell
    /// Mounted and not under a chat pushed over it.
    @State private var isShown = false
    /// The shell's tab is this one, as state: a task's copy of the view
    /// holds `shell` as it was at the tap, so it reads this instead.
    @State private var isTabShown = true
    /// On screen: shown, in the tab that shows. The shell keeps a visited
    /// tab mounted behind the one selected, where `onDisappear` never fires,
    /// so the tab's own flag counts too. Only a visible page polls the feed
    /// and marks cards seen (issue 2515); away, the Chats tab's reader polls.
    private var isVisible: Bool { Self.isVisible(shown: isShown, in: shell) }

    static func isVisible(shown: Bool, in shell: V2ShellContext) -> Bool {
        shown && shell.isTabActive
    }

    /// Still on screen in `visit`, the visit a tap or read began in: what a
    /// read marks seen, highlights or opens, and an action's Undo, wait on
    /// this (issue 2686). An action's task holds a copy of the view whose
    /// environment (`scenePhase`, `shell`) froze at the tap, so this reads
    /// only live sources: `isShown` and `visit` are state, the scene is
    /// AppState's. Another tab selected or the app backgrounded starts a
    /// new visit, so a read begun before either marks nothing, even one
    /// that only starts after it.
    private func isOnScreen(in visit: UUID) -> Bool {
        Self.isOnScreen(shown: isShown, sceneActive: appState.isSceneActive, visit: visit, current: self.visit)
    }

    static func isOnScreen(shown: Bool, sceneActive: Bool, visit: UUID, current: UUID) -> Bool {
        shown && sceneActive && visit == current
    }

    /// A feed read is shown only when it started no earlier than the one on
    /// screen: a poll from before a brief line's Done that lands after the
    /// Done's own reload would bring the unmarked line back.
    static func showsRead(started: Date, shownStarted: Date) -> Bool {
        started >= shownStarted
    }

    /// A brief line marked here stays drawn marked until a feed read that
    /// started after the plugin confirmed it lands; an earlier read, or a
    /// failed one, keeps it.
    static func keepsLineMark(confirmedAt: Date, readStarted: Date) -> Bool {
        confirmedAt >= readStarted
    }

    /// The cards New lists after a read: the ones unseen when the visit's
    /// first read landed, and any unseen one a later read brings, as a card
    /// back from a rest or one Pulse just made (issue 4566). The first read
    /// marks the rest seen, so a later unseen card arrived during the visit.
    static func newCards(_ current: Set<Int>?, after cards: [PulseCard]) -> Set<Int> {
        let unseen = Set(cards.filter { $0.seenAt == nil && !$0.isCleared }.map(\.id))
        return current.map { $0.union(unseen) } ?? unseen
    }
    @ObservedObject var appLanguage = AppLanguageStore.shared

    @State private var page: PulseFeedPage?
    @State private var feedOwner: AppState.DashboardRuntimeOwner?
    @State private var backgroundRequest: UUID?
    @State private var backgroundReview: BackgroundReview?
    @State private var backgroundNote: String?
    @State private var loadError: String?
    @State private var errorMessage: String?
    /// A refusal that landed while the page was hidden, so VoiceOver held
    /// it back: kept through the reads that land before the person comes
    /// back, and cleared by the first read after they've seen it.
    @State private var unseenRefusal: String?
    /// A note on what the last rating changed.
    @State private var learnedNote: String?
    @State private var focusedCard: Int?
    /// VoiceOver lands on the card a Pulse mark opened, as sight does.
    @AccessibilityFocusState private var voiceOverCard: Int?
    @State private var reasonCard: PulseCard?
    @State private var showsLearned = false
    @State private var showsLeftOut = false
    @State private var expandedWhy: Set<Int> = []
    @State private var ratingCards: Set<Int> = []
    @State private var actingCard: Int?
    @State private var finishingCards: Set<Int> = []
    /// A brief's lines marked here (Done, Not now or Undo), shown at once
    /// until the next read of the feed has them: "brief card:item".
    @State private var briefLineMarks: [String: BriefLineMark] = [:]
    /// Items whose brief line mark is on its way, each with its request, so
    /// an older one finishing after a dashboard switch frees only its own.
    @State private var markingLines: [Int: UUID] = [:]
    /// When the feed read the page shows started: an older read that lands
    /// after it is stale and isn't shown.
    @State private var shownReadStart = Date.distantPast
    @State private var showsCleared = false
    /// The filter picked (`PulseFilter.key`); All each visit, so a filter
    /// never hides a new card (desktop issue 1060).
    @State private var pulseFilter: String?
    /// The page's width: from `PulseColumns.minWidth` in a regular-width
    /// window, the cards go in columns across it.
    @State private var pageWidth: CGFloat = 0
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Handled briefs opened again from their folded row.
    @State private var expandedBriefs: Set<Int> = []
    /// The cards unseen at the visit's first read, plus any unseen one a
    /// later read brought (issue 4566): they read as new while it's up.
    @State private var newCards: Set<Int>?
    /// The last Done or Not now, for the Undo bar.
    @State private var undo: PulseUndo?
    /// The + sheet: something for Pulse to bring up later (0.227.0).
    @State private var showsAsk = false
    /// This visit to the page: an action's Undo shows only in the visit
    /// that started it (#2636's review, issue 2633).
    @State private var visit = UUID()
    /// The card Not now asks "until when?" about.
    @State private var restCard: PulseCard?
    /// Quiet for today, or End quiet time, on its way to the plugin.
    @State private var quieting = false
    /// Do it opened their chat but Pulse wasn't told; kept across refreshes
    /// until the card is done.
    @State private var untoldCards: Set<Int> = []
    /// When Do it was last tapped here and Pulse took it: kept across reads,
    /// so the card shows In progress from the tap even when a read began
    /// before it, or the plugin doesn't say (before 0.222.6). Kept with the
    /// card's `createdAt` then: a card back as new no longer takes it.
    @State private var tappedHere: [Int: (at: Date, createdAt: Date?)] = [:]
    /// Suggestions Add or Undo was tapped on: they stay where they are while
    /// the page is up, to show how it went.
    @State private var keptCards: Set<Int> = []
    /// The added suggestion Undo asks about before it comes off the phone.
    @State private var undoCard: PulseCard?
    /// Another combined dashboard's task, open on its own board (`openFarTask`).
    @State private var farTask: FarPulseTaskSheet?
    /// Counts far task taps, so only the last one's lookup opens a sheet.
    @State private var farTaskRequest = 0
    /// The last Open Report tap: an earlier, slower read shows nothing.
    @State private var reportRequest = 0

    private var client: PulseClient { appState.shownPulseClient }

    /// Quiet for today (0.80.2); while Pulse is quiet, the banner says so instead.
    private var offersQuietToday: Bool { canQuiet && page?.quietNow == nil }

    /// Kept out of `body`, whose expression the type-checker otherwise stalls
    /// on (Smoke, #2020). Standing as its tab's root beside a Duo's strip
    /// tabs, Add stays and the rest fold into More, so the buttons iOS
    /// stands down the strip end above the tab bar (issue 4680).
    @ToolbarContentBuilder
    private var pageToolbar: some ToolbarContent {
        if appState.pulseTakesAsks {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showsAsk = true
                } label: {
                    Label(AppLocalization.string("Add to Pulse", table: .pulse), systemImage: "plus")
                }
                .accessibilityIdentifier("pulse.add")
            }
        }
        if foldsSecondaryButtons {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    secondaryButtons
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .accessibilityIdentifier("pulse.more")
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                secondaryButtons
            }
        }
    }

    /// Quiet for today, What Pulse left out and What Pulse learned: in the
    /// toolbar, or in its More menu (`foldsSecondaryButtons`).
    @ViewBuilder
    private var secondaryButtons: some View {
        if offersQuietToday {
            Button {
                quiet(true)
            } label: {
                Label(AppLocalization.string("Quiet for today"), systemImage: "moon.zzz")
            }
            .disabled(quieting)
            .accessibilityIdentifier("pulse.quiet-today")
        }
        if appState.pulseExplainsLearning {
            Button {
                showsLeftOut = true
            } label: {
                Label(AppLocalization.string("What Pulse left out"), systemImage: "tray.full")
            }
            .accessibilityIdentifier("pulse.left-out")
        }
        Button {
            showsLearned = true
        } label: {
            Label(AppLocalization.string("What Pulse learned"), systemImage: "slider.horizontal.3")
        }
        .accessibilityIdentifier("pulse.learned")
    }

    /// More than the strip holds beside the tabs (`V2StatusStrip.pageToolbarLimit`).
    private var foldsSecondaryButtons: Bool {
        Self.foldsSecondaryButtons(besideStripTabs: shell.foldsPageToolbar, takesAsks: appState.pulseTakesAsks,
                                   offersQuiet: offersQuietToday, explainsLearning: appState.pulseExplainsLearning)
    }

    /// Quiet, Left out and Learned fold into More beside the strip's tabs
    /// once Add and they come to more than the strip holds there; one of
    /// them alone stays a button.
    static func foldsSecondaryButtons(besideStripTabs: Bool, takesAsks: Bool, offersQuiet: Bool, explainsLearning: Bool) -> Bool {
        guard besideStripTabs else { return false }
        let secondary = 1 + (offersQuiet ? 1 : 0) + (explainsLearning ? 1 : 0)
        return (takesAsks ? 1 : 0) + secondary > V2StatusStrip.pageToolbarLimit
    }

    var body: some View {
        pageWithDialogs
        .task(id: PulseRefreshKey(dashboard: appState.pulseDashboardID, active: isVisible && scenePhase == .active,
                                  served: appState.pulsePlugin.reports(PulseClient.feedCapability),
                                  available: appState.readingPulseRuntime { appState.showsPulseScreen })) {
            guard isVisible, scenePhase == .active else { return }
            // This task ends with the visit (its key), so the visit it
            // starts in is the one each of its reads belongs to.
            let visit = self.visit
            // A card asked for while the tab was hidden opens on the cards
            // the page already has, without waiting on a read that may fail.
            // One the page doesn't have yet waits for the read that brings it.
            if let request = appState.pulseOpenRequest,
               request.card == nil || page?.cards.contains(where: { $0.id == request.card }) == true {
                focus(request)
            }
            // Cards that come in while the page is open show up too, and the
            // feed is read again once the plugin answers after a launch.
            while !Task.isCancelled {
                await load(in: visit)
                // Hidden or replaced meanwhile: the other dashboards' reads
                // wait for the page to show again.
                guard !Task.isCancelled else { break }
                // The other combined dashboards' chips (all-live stage 4d).
                await appState.readOtherCombinedDashboardsPulse()
                // Another's feed shown here: the one on screen's chip and the
                // tab's dot keep up from its own read meanwhile.
                if appState.pulseRuntime != nil, !appState.pulseFeedIsFresh(within: AppState.combinedDashboardPulseMaxAge) {
                    await appState.refreshPulseFeed()
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .task(id: undo?.id) {
            guard undo != nil else { return }
            try? await Task.sleep(for: .seconds(6))
            // A newer undo restarted this task: that one clears its own bar.
            guard !Task.isCancelled else { return }
            withAnimation(ConduitMotion.ease(reduceMotion: UIAccessibility.isReduceMotionEnabled)) { undo = nil }
        }
        .onAppear {
            isShown = true
            isTabShown = shell.isTabActive
        }
        .onDisappear {
            isShown = false
            leaveVisit()
            // Another dashboard's Pulse, shown from its chip, goes back to
            // the one on screen's as the page leaves.
            appState.pulseShownDashboardID = nil
        }
        // Another tab selected over a page kept mounted: the visit ends as if
        // it had gone, so the next one marks its own new cards.
        .onChange(of: shell.isTabActive) { _, active in
            isTabShown = active
            if !active {
                leaveVisit()
                appState.pulseShownDashboardID = nil
            }
        }
        // Backgrounded: a read already under way (a retry or reload outside
        // the page's task) belongs to the visit before, so it marks nothing
        // seen. The page's cards and highlights stay for the return.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { visit = UUID() }
        }
        .onChange(of: appState.pulseDashboardID) { _, _ in
            // A report still being read for the last dashboard never opens,
            // even after coming back to it.
            reportRequest += 1
            reasonCard = nil
            restCard = nil
            undoCard = nil
            keptCards = []
            errorMessage = nil
            // Another dashboard: its own cards.
            page = nil
            feedOwner = nil
            backgroundRequest = nil
            backgroundReview = nil
            backgroundNote = nil
            loadError = nil
            learnedNote = nil
            focusedCard = nil
            expandedWhy = []
            ratingCards = []
            finishingCards = []
            briefLineMarks = [:]
            markingLines = [:]
            shownReadStart = .distantPast
            actingCard = nil
            showsCleared = false
            expandedBriefs = []
            newCards = nil
            pulseFilter = nil
            undo = nil
            untoldCards = []
            tappedHere = [:]
        }
        .onChange(of: appState.pulseOpenRequest) { _, request in
            // Only the page on screen: one covered by a chat leaves it to the one pushed over it.
            if let request, isVisible { focus(request) }
        }
        .onChange(of: page) { _, page in
            // Done, Not now and Undo here change the cards before the next
            // read: the Pulse widget reads again too (issue 2190).
            // The widget shows the one on screen's Pulse.
            if let page, appState.pulseRuntime == nil { appState.pulseWidgetFeedChanged(page) }
        }
    }

    private var pageWithDialogs: some View {
        pageSheets
        .onChange(of: visit) { _, _ in
            backgroundRequest = nil
            backgroundReview = nil
            backgroundNote = nil
        }
        .sheet(item: $backgroundReview) { review in
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(verbatim: review.action + " · " + review.offer.profile).scaledFont(.headline)
                        Text(verbatim: review.text).textSelection(.enabled)
                        Text(AppLocalization.string("Runs separately. Bot Chat can see the task without getting a message.", table: .pulse))
                            .foregroundStyle(.secondary)
                        Button(AppLocalization.string("Start task", table: .pulse)) {
                            guard backgroundReview?.id == review.id else { return }
                            backgroundReview = nil
                            backgroundStep(review, confirm: review.token)
                        }.buttonStyle(.borderedProminent)
                    }.padding()
                }
                .navigationTitle(AppLocalization.string("Background task", table: .pulse))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(AppLocalization.string("Cancel")) { backgroundReview = nil }
                    }
                }
            }
        }
        .alert(AppLocalization.string("Background task", table: .pulse),
               isPresented: Binding(get: { backgroundNote != nil }, set: { if !$0 { backgroundNote = nil } })) {
            Button(AppLocalization.string("OK")) { backgroundNote = nil }
        } message: { Text(verbatim: backgroundNote ?? "") }
        .confirmationDialog(
            AppLocalization.string("What was wrong with it?", table: .pulse),
            isPresented: Binding(get: { reasonCard != nil }, set: { if !$0 { reasonCard = nil } }),
            titleVisibility: .visible,
            presenting: reasonCard
        ) { card in
            ForEach(appState.pulseDownReasons) { reason in
                Button(reason.title) { rate(card, up: false, reason: reason) }
            }
            Button(AppLocalization.string("Just thumbs down", table: .pulse)) { rate(card, up: false, reason: nil) }
        } message: { _ in
            Text("A reason changes what Pulse does right away, and you can undo it under What Pulse learned. Just thumbs down only teaches Pulse.")
        }
        .confirmationDialog(
            AppLocalization.string("Not now, until when?", table: .pulse),
            isPresented: Binding(get: { restCard != nil }, set: { if !$0 { restCard = nil } }),
            titleVisibility: .visible,
            presenting: restCard
        ) { card in
            ForEach(appState.pulseRestChoices(night: page?.night, brief: page?.briefTime)) { rest in
                Button(rest.title) { dismiss(card, true, until: rest) }
            }
            // No Done on it (a whole report): the only way off the screen for good.
            if appState.canPutPulseCardAwayForGood(card) {
                Button(AppLocalization.string("Skip") + " · " + AppLocalization.string("Don't bring it back", table: .pulse)) {
                    dismiss(card, true)
                }
            }
        } message: { card in
            // With Don't bring it back in the menu, "then" is only the times'.
            if appState.canPutPulseCardAwayForGood(card) {
                Text(AppLocalization.string("With a time, it comes back as new then.", table: .pulse))
            } else {
                Text("It comes back as new then, unless it got done meanwhile.")
            }
        }
        .confirmationDialog(
            undoCard?.proposal?.isEvent == false ? AppLocalization.string("Remove it from your reminders?", table: .pulse)
                : AppLocalization.string("Remove it from your calendar?", table: .pulse),
            isPresented: Binding(get: { undoCard != nil }, set: { if !$0 { undoCard = nil } }),
            titleVisibility: .visible,
            presenting: undoCard
        ) { card in
            Button(AppLocalization.string("Remove"), role: .destructive) { undoProposal(card) }
        } message: { card in
            Text(verbatim: card.proposal?.line ?? card.title)
        }
    }

    private var pageSheets: some View {
        pageScaffold
        .sheet(isPresented: $showsLearned) {
            // The visit is read at the sheet's tap, not when the plugin
            // answers, which may be after the page hid (issue 2686).
            PulseLearnedSheet(currentVisit: { visit }) { visit in
                learnedNote = nil  // it may name a lesson just undone
                Task { await load(in: visit) }
            }
            .environmentObject(appState)
        }
        .sheet(item: $farTask) { sheet in
            KanbanTaskDetailView(task: sheet.task)
                .environment(sheet.store)
                .environmentObject(appState)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: appState.pulseDashboardID) { _, shown in
            // Its board is the Pulse's it came from: another one shown closes it.
            if let open = farTask, open.dashboardID != shown { farTask = nil }
        }
        .sheet(isPresented: $showsAsk) {
            PulseAskSheet(currentVisit: { visit }) { id, at, visit in
                showUndo(.asked, card: id, back: at, visit: visit)
            }
            .environmentObject(appState)
        }
        .sheet(isPresented: $showsLeftOut) {
            PulseLeftOutSheet(currentVisit: { visit }) { card, visit in
                // It shows as new, at the card, once the sheet is down.
                newCards?.insert(card)
                Task {
                    await load(in: visit)
                    // Left meanwhile: the card waits, unfocused, for the next visit.
                    if isOnScreen(in: visit) { focus(PulseOpenRequest(card: card)) }
                }
            }
            .environmentObject(appState)
        }
    }

    private var pageScaffold: some View {
        ZStack {
            V2Backdrop(drifts: false)
            content
                // A chip per combined dashboard (all-live stage 4d).
                .safeAreaInset(edge: .top, spacing: 0) { PulseDashboardChips() }
        }
        .navigationTitle(Text("Pulse"))
        .navigationBarTitleDisplayMode(.large)
        .toolbar { pageToolbar }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Stacked on the call bar, so it never covers the call's controls.
            VStack(spacing: 0) {
                if let undo {
                    undoBar(undo)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                V2ListCallBar()
            }
        }
    }

    @ViewBuilder private func emptyPage(_ page: PulseFeedPage) -> some View {
        VStack(spacing: 12) {
            if let trouble = page.trouble {
                troubleBanner(trouble)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            ForEach(page.lostAccess) { lost in
                troubleBanner(lost.line, id: "pulse.lostAccess.\(lost.source.rawValue)")
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            if page.quietNow != nil {
                quietBanner(page)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            if let errorMessage {
                Text(verbatim: errorMessage)
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
            }
            ContentUnavailableView {
                Label(AppLocalization.string("Nothing yet", table: .pulse), systemImage: "waveform.path.ecg")
            } description: {
                Text("Your reports, your morning brief and the news on what Hermes promised to check land here.")
            } actions: {
                if appState.pulseExplainsLearning {
                    Button(AppLocalization.string("What Pulse left out")) { showsLeftOut = true }
                }
                if hasHomeChat {
                    Button(AppLocalization.string("Open Pulse's chat", table: .pulse)) { openHomeChat() }
                }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let page {
            if page.cards.isEmpty {
                // Its banners (turns failing, each source Pulse lost sight of, quiet) can
                // outgrow a small screen at large text: then it scrolls, so the buttons stay reachable.
                ViewThatFits(in: .vertical) {
                    emptyPage(page)
                    ScrollView { emptyPage(page) }
                }
            } else {
                cardList(page)
            }
        } else if let loadError {
            ContentUnavailableView {
                Label(AppLocalization.string("Couldn't read Pulse", table: .pulse), systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: loadError)
            } actions: {
                Button(AppLocalization.string("Try again")) {
                    let visit = self.visit
                    Task { await load(in: visit) }
                }
            }
        } else {
            ProgressView()
        }
    }

    private func cardList(_ page: PulseFeedPage) -> some View {
        let layout = PulseLayout(cards: page.cards, keeping: keptCards.union(focusedCard.map { [$0] } ?? []))
        let filters = PulseFilter.filters(layout)
        // A filter whose last card went falls back to All.
        let picked = filters.contains { $0.key == pulseFilter } ? pulseFilter : nil
        let shows = { (card: PulseCard) in picked == nil || PulseFilter.of(card).key == picked }
        let briefs = layout.briefs.filter { shows($0.card) }
        let fresh = layout.open.filter { newCards?.contains($0.id) == true && shows($0) }
        let earlier = layout.open.filter { newCards?.contains($0.id) != true && shows($0) }
        // A brief's new cards count too, though they show in its block; one
        // that brought none counts as one.
        let freshInBriefs = layout.briefs.flatMap { $0.isSummary ? [$0.card] : $0.items }
            .filter { !$0.isCleared && newCards?.contains($0.id) == true }
        // Under a filter, only the new cards it shows (a brief's when Morning brief is picked).
        let newCount = picked == nil ? layout.open.filter { newCards?.contains($0.id) == true }.count + freshInBriefs.count
            : fresh.count + (briefs.isEmpty ? 0 : freshInBriefs.count)
        let wide = sizeClass == .regular && pageWidth >= PulseColumns.minWidth
        return ScrollViewReader { proxy in
            Group {
                if wide {
                    // A wide window (desktop issue 1060): the brief in a
                    // column, the cards in two columns beside it, or three
                    // without it. A ScrollView, so Not now is a long press.
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            topRows(page, layout, new: newCount, filters: filters, picked: picked)
                            HStack(alignment: .top, spacing: 16) {
                                if !briefs.isEmpty {
                                    VStack(alignment: .leading, spacing: 12) {
                                        ForEach(briefs) { brief in
                                            VStack(alignment: .leading, spacing: 0) { briefRows(brief, wide: true) }
                                        }
                                    }
                                    .containerRelativeFrame(.horizontal) { width, _ in max(0, (width - 32 - 32) / 3) }
                                }
                                VStack(alignment: .leading, spacing: 12) {
                                    let columns = briefs.isEmpty ? 3 : 2
                                    if !fresh.isEmpty {
                                        sectionHeading(AppLocalization.string("New"))
                                        cardColumns(fresh, count: columns)
                                    }
                                    if !earlier.isEmpty {
                                        if !fresh.isEmpty {
                                            sectionHeading(AppLocalization.string("Earlier", table: .pulse))
                                        }
                                        cardColumns(earlier, count: columns)
                                    }
                                    if picked == nil, layout.clearedCount > 0 {
                                        clearedToggle(count: layout.clearedCount)
                                        if showsCleared {
                                            ForEach(layout.clearedBriefs) { brief in
                                                VStack(alignment: .leading, spacing: 0) { briefRows(brief, wide: true) }
                                            }
                                            cardColumns(layout.cleared, count: columns)
                                        }
                                    }
                                    if picked == nil { homeChatRow }
                                }
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                    .scrollContentBackground(.hidden)
                } else {
                    List {
                        Group {
                            topRows(page, layout, new: newCount, filters: filters, picked: picked)
                            ForEach(briefs) { brief in
                                briefRows(brief)
                            }
                            if !fresh.isEmpty {
                                sectionHeading(AppLocalization.string("New"))
                                ForEach(fresh) { card in listedCard(card) }
                            }
                            if !earlier.isEmpty {
                                if !fresh.isEmpty || !briefs.isEmpty {
                                    sectionHeading(AppLocalization.string("Earlier", table: .pulse))
                                }
                                ForEach(earlier) { card in listedCard(card) }
                            }
                            if picked == nil, layout.clearedCount > 0 {
                                clearedToggle(count: layout.clearedCount)
                                if showsCleared {
                                    ForEach(layout.clearedBriefs) { brief in
                                        briefRows(brief)
                                    }
                                    ForEach(layout.cleared) { card in listedCard(card) }
                                }
                            }
                            if picked == nil { homeChatRow }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pageWidth = $0 }
            // A filter whose last card went is cleared, so a card under it
            // coming back later doesn't pick it again and hide the rest.
            .onChange(of: picked == nil && pulseFilter != nil) { _, gone in
                if gone { pulseFilter = nil }
            }
            .onChange(of: focusedCard) { _, card in
                guard let card else { return }
                // A card a mark points at shows whatever the filter.
                pulseFilter = nil
                withAnimation { proxy.scrollTo(card, anchor: .top) }
                // Once the scroll has brought the card into the list.
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard focusedCard == card else { return }
                    voiceOverCard = card
                }
            }
            .onAppear {
                guard let card = focusedCard else { return }
                proxy.scrollTo(card, anchor: .top)
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard focusedCard == card else { return }
                    voiceOverCard = card
                }
            }
        }
    }

    /// What sits over the cards: the quiet banner, how many are new, the
    /// filters, and any note.
    @ViewBuilder private func topRows(_ page: PulseFeedPage, _ layout: PulseLayout, new count: Int,
                                      filters: [PulseFilter], picked: String?) -> some View {
        if let trouble = page.trouble { troubleBanner(trouble).pulseRow() }
        ForEach(page.lostAccess) { lost in troubleBanner(lost.line, id: "pulse.lostAccess.\(lost.source.rawValue)").pulseRow() }
        if page.quietNow != nil { quietBanner(page).pulseRow() }
        summary(layout, new: count).pulseRow()
        if !filters.isEmpty { filterRow(filters, picked: picked).pulseRow() }
        if let learnedNote {
            Label {
                Text(verbatim: learnedNote)
            } icon: {
                Image(systemName: "sparkles")
            }
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .pulseRow()
        }
        if let errorMessage {
            Text(verbatim: errorMessage)
                .scaledFont(.footnote)
                .foregroundStyle(.red)
                .padding(.horizontal, 4)
                .pulseRow()
        }
    }

    /// Pulse's filters (desktop issue 1060): All, then each heading with its
    /// count, a status card's Warning and Failing in their colours.
    private func filterRow(_ filters: [PulseFilter], picked: String?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                filterChip(AppLocalization.string("All"), count: filters.reduce(0) { $0 + $1.count }, on: picked == nil, tone: nil) {
                    pulseFilter = nil
                }
                ForEach(filters) { filter in
                    filterChip(filter.title, count: filter.count, on: picked == filter.key, tone: filter.tone) {
                        pulseFilter = filter.key
                    }
                }
            }
            .padding(3)
            .background(Capsule().fill(.thinMaterial))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        }
        .scrollClipDisabled()
        .accessibilityIdentifier("pulse.filters")
    }

    private func filterChip(_ title: String, count: Int, on: Bool, tone: PulseLook.State?, pick: @escaping () -> Void) -> some View {
        Button {
            Haptics.light()
            pick()
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: title)
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(tone == .warn ? Color.orange : tone == .fail ? Color.red : Color.primary)
                Text(verbatim: "\(count)")
                    .scaledFont(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 32)
            .background(Capsule().fill(on ? Color.conduitAccent.opacity(0.22) : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Cards in columns on a wide window, each into the shortest column so
    /// far; Not now on a long press, as a ScrollView has no swipe.
    private func cardColumns(_ cards: [PulseCard], count: Int) -> some View {
        PulseColumnsLayout(count: count, spacing: 16) {
            ForEach(cards) { card in
                cardView(card)
                    .accessibilityElement(children: .contain)
                    .accessibilityFocused($voiceOverCard, equals: card.id)
                    .id(card.id)
                    .contextMenu { notNowButton(card) }
                    .layoutValue(key: PulseCardKey.self, value: card.id)
            }
        }
    }

    /// The line under the title: how many are new, or that nothing is open.
    @ViewBuilder private func summary(_ layout: PulseLayout, new count: Int) -> some View {
        if count > 0 || layout.isCaughtUp {
            Text(verbatim: count > 0 ? AppLocalization.string("\(count) new since you last looked", table: .pulse)
                                     : AppLocalization.string("You're all caught up", table: .pulse))
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(verbatim: title)
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .padding(.top, 6)
            .accessibilityAddTraits(.isHeader)
            .pulseRow()
    }

    private func listedCard(_ card: PulseCard) -> some View {
        cardView(card)
            .accessibilityElement(children: .contain)
            .accessibilityFocused($voiceOverCard, equals: card.id)
            .id(card.id)
            .swipeActions(edge: .trailing, allowsFullSwipe: true) { notNowButton(card) }
            .macSwipeActionsMenu { notNowButton(card) }
            .pulseRow()
    }

    /// Not now: off the list, nothing learned. A plugin before 0.68.0 can't
    /// take it; one from 0.78.3 asks until when, and the card comes back then.
    /// A card with no Done can also be put away for good there.
    /// On a suggestion it's for good: it won't be added.
    @ViewBuilder private func notNowButton(_ card: PulseCard) -> some View {
        if card.isProposal {
            if card.proposal?.state == .waiting {
                Button {
                    guard !isBusy(card) else { return }
                    Haptics.light()
                    dismissProposal(card)
                } label: {
                    Label(AppLocalization.string("Not now"), systemImage: "clock")
                }
                .tint(.gray)
            }
        } else if card.dismissedAt == nil, card.doneAt == nil, canDismiss {
            Button {
                // One request per card: not while its Done is still out.
                guard !isBusy(card) else { return }
                Haptics.light()
                if canChooseRest {
                    restCard = card
                } else {
                    dismiss(card, true)
                }
            } label: {
                Label(AppLocalization.string("Not now"), systemImage: "clock")
            }
            .tint(.gray)
        }
    }

    private var canDismiss: Bool { appState.pulsePlugin.reports(PulseClient.dismissCapability) }
    private var canChooseRest: Bool { appState.pulsePlugin.reports(PulseClient.restCapability) }
    private var canQuiet: Bool { appState.pulsePlugin.reports(PulseClient.quietCapability) }

    /// Pulse is quiet (0.80.2): until when, and for a spell (a vacation, or
    /// Quiet for today) End quiet time. A quiet day ends on its own. Until
    /// when is the moment it ends (`quiet_ends_at`) in the phone's own days,
    /// as the user will live it; Settings shows a vacation's day as the
    /// plugin keeps it, in its time zone.
    private func quietBanner(_ page: PulseFeedPage) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "moon.zzz.fill")
                    .scaledFont(.title3)
                    .foregroundStyle(Color.conduitAccent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pulse is quiet")
                        .scaledFont(.subheadline.weight(.semibold))
                    if let end = page.quietEndsAt {
                        Text(verbatim: PulseQuiet.backText(end))
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if page.quietNow == .until, canQuiet {
                Button {
                    quiet(false)
                } label: {
                    Text(verbatim: AppLocalization.string("End quiet time", table: .pulse))
                        .scaledFont(.footnote.weight(.semibold))
                        .frame(minHeight: 44)  // a full 44 pt to tap
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(quieting)
                .accessibilityIdentifier("pulse.quiet-end")
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.thinMaterial))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
    }

    /// Pulse's turns keep failing (plugin 0.225.0), in the plugin's own
    /// words: on Eric's host every turn failed for three days and the screen
    /// just stopped getting reports and briefs (2026-12-03). The same banner
    /// says what Pulse lost sight of (plugin 0.293.0, PulseLostAccess).
    private func troubleBanner(_ trouble: String, id: String = "pulse.trouble") -> some View {
        Label {
            Text(verbatim: trouble)
                .scaledFont(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.thinMaterial))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    // MARK: Morning brief

    /// A morning brief and the cards it brought, as one block, or folded to
    /// one row that opens it again: once the user folds it, or once
    /// everything in it is handled (`PulseLayout.Brief.isFolded`).
    @ViewBuilder private func briefRows(_ brief: PulseLayout.Brief, wide: Bool = false) -> some View {
        // Open when a Pulse mark pointed at it or one of its cards, even before focus() could expand it.
        if brief.isFolded(folded: appState.readingPulseRuntime({ appState.pulseBriefFold(brief.id) }),
                          opened: expandedBriefs.contains(brief.id), focused: focusedCard) {
            foldedBriefRow(brief)
                .id(brief.card.id)
                .pulseRow()
        } else {
            briefHeader(brief)
                .id(brief.card.id)
                .pulseRow(bottom: brief.isSummary ? 6 : 0)
            ForEach(Array(brief.items.enumerated()), id: \.element.id) { index, item in
                briefItem(item, last: index == brief.items.count - 1)
                    .accessibilityElement(children: .contain)
                    .accessibilityFocused($voiceOverCard, equals: item.id)
                    .id(item.id)
                    .pulseNotNow(wide: wide) { notNowButton(item) }
                    .pulseRow(top: 0, bottom: index == brief.items.count - 1 ? 6 : 0)
            }
        }
    }

    private static let briefShape: CGFloat = 22

    private func briefHeader(_ brief: PulseLayout.Brief) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "sunrise")
                    .foregroundStyle(Color.conduitAccent)
                    .accessibilityHidden(true)
                // At a large text size the stamp goes under the title, so
                // the title isn't squeezed into breaking mid-word.
                let title = Text("Morning brief")
                    .scaledFont(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($voiceOverCard, equals: brief.card.id)
                let stamp = briefStamp(brief).map {
                    Text(verbatim: $0)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        title
                        Spacer(minLength: 0)
                        stamp
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        title
                        stamp
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Read it, fold it: it stays one row, here and after a relaunch, until it's opened again.
                Button {
                    fold(brief, true)
                } label: {
                    Image(systemName: "chevron.up")
                        .scaledFont(.footnote.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(AppLocalization.string("Fold the morning brief", table: .pulse))
                .accessibilityIdentifier("pulse.brief.fold")
            }
            // In its parts when the plugin sends them (0.150.0), else as Hermes wrote it.
            if let parts = brief.card.look?.briefParts,
               !(parts.summary.isEmpty && parts.today.isEmpty && parts.open.isEmpty && parts.held == 0) {
                PulseBriefParts(summary: parts.summary, today: briefLines(parts.today, in: brief.card),
                                open: briefLines(parts.open, in: brief.card), heldCount: parts.held,
                                mark: { line, mark in markBriefLine(brief.card, line, mark) }, busy: Set(markingLines.keys))
            } else if !brief.card.news.isEmpty {
                Text(brief.card.formattedNews)
                    .scaledFont(.subheadline)
                    .foregroundStyle(Color.primary.opacity(0.86))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(briefBackground(top: true, bottom: brief.isSummary))
    }

    /// "08:00 · 2 left", or "08:00" for a brief that brought no cards
    /// (nothing, when it has no time either).
    private func briefStamp(_ brief: PulseLayout.Brief) -> String? {
        let time = brief.card.createdAt.map { $0.formatted(date: .omitted, time: .shortened) }
        if brief.isSummary { return time }
        let left = brief.isHandled ? AppLocalization.string("All handled", table: .pulse)
            : AppLocalization.string("\(Int(brief.left)) left", table: .pulse)
        return [time, left].compactMap { $0 }.joined(separator: " · ")
    }

    private func briefItem(_ card: PulseCard, last: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle()
                .fill(Color.conduitAccent.opacity(0.2))
                .frame(height: 1)
                .padding(.horizontal, -16)
            if card.isCleared {
                HStack(spacing: 8) {
                    // Put away by Pulse following the calendar (notifier issue 1334): not done, so no check.
                    Image(systemName: card.isResting ? "clock" : card.isPutAwayByCalendar ? "calendar" : "checkmark.circle")
                        .foregroundStyle(card.isResting || card.isPutAwayByCalendar ? Color.secondary : Color.green)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.formattedNews)
                            .scaledFont(.subheadline)
                            .strikethrough(card.doneAt != nil)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        if card.isPutAwayByCalendar {
                            Text(verbatim: card.clearedTitle)
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                        }
                        // Put off until a time: when it comes back, as a cleared card says it, and
                        // Wrong time's says why. Done meanwhile, it doesn't come back.
                        if card.isResting, let back = card.restUntil {
                            Text(verbatim: card.isAwayForWrongTime
                                ? PulseDownReason.wrongTime.title + " · " + PulseRest.backText(back)
                                : PulseRest.backText(back))
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    clearedUndoButton(card)
                }
                .padding(.vertical, 4)
                sourceLink(card)
            } else {
                topicLine(card)
                if let look = card.look {
                    // Held in the brief, a pick keeps the frame's headline and
                    // sentence; its buttons stay the block's row.
                    lookWords(card, look: look)
                } else {
                    Text(card.formattedNews)
                        .scaledFont(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                lookBody(card)
                sourceLink(card)
                inProgressLabel(card)
                whyNote(card)
                actionRow(card)
            }
        }
        // One in progress after Do it steps back, as a card does.
        .opacity(card.isInProgress ? 0.7 : 1)
        .padding(.horizontal, 16)
        .padding(.top, 0)
        .padding(.bottom, last ? 12 : 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The card a Pulse mark opened, marked as a standalone card's stroke would.
        .overlay(alignment: .leading) {
            if focusedCard == card.id {
                Capsule().fill(Color.conduitAccent).frame(width: 3).padding(.vertical, 10).padding(.leading, 4)
            }
        }
        .background(briefBackground(top: false, bottom: last))
    }

    private func briefBackground(top: Bool, bottom: Bool) -> some View {
        let radius = Self.briefShape
        return UnevenRoundedRectangle(topLeadingRadius: top ? radius : 0, bottomLeadingRadius: bottom ? radius : 0,
                                      bottomTrailingRadius: bottom ? radius : 0, topTrailingRadius: top ? radius : 0,
                                      style: .continuous)
            .fill(Color.conduitAccent.opacity(0.10))
    }

    /// Opens the brief, or folds it, as the user left it: a fold is kept
    /// for that brief (AppState.pulseFoldedBriefs) until a card in it comes
    /// back open. Folding the brief a Pulse mark pointed into lets the
    /// mark's card go, so it folds at once; an older brief all handled then
    /// goes back to Done and cleared, where it was before the mark.
    private func fold(_ brief: PulseLayout.Brief, _ folded: Bool) {
        Haptics.selection()
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            if folded {
                expandedBriefs.remove(brief.id)
                if let focused = focusedCard, focused == brief.id || brief.items.contains(where: { $0.id == focused }) {
                    focusedCard = nil
                    voiceOverCard = nil
                }
            } else {
                expandedBriefs.insert(brief.id)
            }
            appState.readingPulseRuntime { appState.foldPulseBrief(brief.id, open: folded ? brief.openCards : nil) }
        }
    }

    /// A folded brief: when it came and what's left in it ("08:00 · 2 left",
    /// "All handled"), and a tap opens it.
    private func foldedBriefRow(_ brief: PulseLayout.Brief) -> some View {
        Button {
            fold(brief, false)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "sunrise")
                    .foregroundStyle(Color.conduitAccent)
                    .accessibilityHidden(true)
                let title = Text("Morning brief")
                    .scaledFont(.subheadline)
                    .foregroundStyle(.primary)
                let stamp = briefStamp(brief).map {
                    Text(verbatim: $0)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                // As the open brief's header: the stamp under the title when
                // a large text size leaves no room beside it.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        title
                        Spacer(minLength: 0)
                        stamp
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        title
                        stamp
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: "chevron.down")
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.conduitAccent.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.conduitAccent.opacity(0.24)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isHeader)
        .accessibilityHint(Text(AppLocalization.string("Shows what the brief brought", table: .pulse)))
        .accessibilityFocused($voiceOverCard, equals: brief.card.id)
        .accessibilityIdentifier("pulse.brief.open")
    }

    // MARK: Done and cleared

    private func clearedToggle(count: Int) -> some View {
        Button {
            Haptics.selection()
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { showsCleared.toggle() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                Text(AppLocalization.string("Done and cleared", table: .pulse))
                Text(verbatim: "\(count)")
                    .foregroundStyle(.conduitTertiary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .rotationEffect(.degrees(showsCleared ? 180 : 0))
            }
            .scaledFont(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.secondary.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
        .accessibilityHint(Text(AppLocalization.string("Shows the cards that are done or swiped away", table: .pulse)))
        .accessibilityAddTraits(showsCleared ? .isSelected : [])
        .accessibilityIdentifier("pulse.done-cards")
        .pulseRow()
    }

    /// Whether the Pulse shown has named its own chat.
    private var hasHomeChat: Bool { appState.readingPulseRuntime { appState.pulseHomeChat != nil } }

    private func openHomeChat() {
        Haptics.selection()
        appState.openPulseHomeChat(for: appState.pulseDashboardID)
    }

    /// Pulse's own chat, which no list shows, under everything (issue 4139):
    /// its briefs and reports as it wrote them, and a place to answer it.
    @ViewBuilder private var homeChatRow: some View {
        if hasHomeChat {
            Button {
                openHomeChat()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bubble.left")
                    Text(AppLocalization.string("Open Pulse's chat", table: .pulse))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .scaledFont(.caption.weight(.semibold))
                }
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("pulse.home-chat")
            .pulseRow()
        }
    }

    // MARK: Undo

    private func undoBar(_ undo: PulseUndo) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: undo.message)
                .scaledFont(.subheadline)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button(AppLocalization.string("Undo")) {
                Haptics.selection()
                withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { self.undo = nil }
                if undo.action == .asked {
                    // Added with +: its remembered item, not a card.
                    let client = client
                    let dashboard = appState.pulseDashboardID
                    let visit = visit
                    Task {
                        do {
                            // False: Pulse already brought it up (its time came), so
                            // nothing was taken back; say so rather than read as done
                            // (desktop issue 1825). Only while the page is still shown,
                            // so the note isn't read over a screen they moved to.
                            let forgotten = try await client.forget(id: undo.card)
                            if !forgotten, appState.pulseDashboardID == dashboard, isOnScreen(in: visit) {
                                showError(Self.alreadyBroughtUpNote)
                            }
                        } catch {
                            // Said only while the page is still shown, as the note above.
                            guard appState.pulseDashboardID == dashboard, isOnScreen(in: visit) else { return }
                            showError(PulseRefusal.message(for: error))
                            // Not taken back: the bar comes back so Undo can be tried again.
                            if self.undo == nil { self.undo = undo }
                        }
                    }
                } else if let card = page?.cards.first(where: { $0.id == undo.card }) {
                    switch undo.action {
                    case .dismissed: dismiss(card, false)
                    case .done: markDone(card, false)
                    case .asked: break
                    }
                }
            }
            .scaledFont(.subheadline.weight(.semibold))
            .tint(.conduitAccent)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12)))
        .accessibilityElement(children: .contain)
    }

    /// What one visit to the page leaves behind, cleared when it ends.
    private func leaveVisit() {
        reasonCard = nil
        restCard = nil
        undoCard = nil
        keptCards = []
        newCards = nil
        pulseFilter = nil
        focusedCard = nil
        voiceOverCard = nil
        undo = nil  // an undo belongs to the visit that made it
        visit = UUID()
        expandedBriefs = []
        expandedWhy = []
    }

    private func showUndo(_ action: PulseUndo.Action, card: Int, back: Date? = nil, rest: PulseRest? = nil,
                          visit: UUID) {
        // The page was left before the plugin answered: no bar comes back
        // later, in this visit or the next.
        guard isOnScreen(in: visit) else { return }
        var message = AppLocalization.string("Marked done", table: .pulse)
        if action == .asked, let back {
            // Added with + (0.227.0): ``card`` is its remembered item, ``back`` when it comes up.
            message = AppLocalization.string("Pulse will bring it up \(PulseAskSheet.whenText(back))", table: .pulse)
        } else if action == .dismissed {
            message = AppLocalization.string("Moved to Done and cleared. Pulse learned nothing from it.", table: .pulse)
            // Put off until a time: the one the plugin set, as the cleared row says it.
            // +30 minutes says what was chosen: its time can fall after midnight.
            if let back { message = PulseRest.undoMessage(chosen: rest, back: back) }
        }
        // Called after the plugin answers: read the setting at animation time.
        withAnimation(ConduitMotion.ease(reduceMotion: UIAccessibility.isReduceMotionEnabled)) { undo = PulseUndo(card: card, action: action, message: message) }
        AccessibilityNotification.Announcement(message).post()
    }

    /// A card's request failed. It shows at the top of the list, which can
    /// be far above the card tapped, so VoiceOver says it too, but only
    /// while the page is shown (its tab selected, the app in front): never
    /// over a tab or app the person moved to while the request was out.
    /// The words stay on the page for its next look.
    private func showError(_ message: String) {
        errorMessage = message
        unseenRefusal = announce(message) ? nil : message
    }

    /// Said by VoiceOver only while the page is shown: a refusal or a
    /// suggestion's outcome that lands after the person moved on stays on
    /// the page and isn't read over where they are.
    @discardableResult
    private func announce(_ message: String) -> Bool {
        guard Self.announces(shown: isShown, tabShown: isTabShown, sceneActive: appState.isSceneActive) else { return false }
        AccessibilityNotification.Announcement(message).post()
        return true
    }

    static func announces(shown: Bool, tabShown: Bool, sceneActive: Bool) -> Bool {
        shown && tabShown && sceneActive
    }

    /// The error line and the refusal not seen yet once a read lands: a
    /// refusal shown while the page was hidden stays until the first read
    /// the person is on screen for, which marks it seen; any other error
    /// line (or one a newer one replaced) clears (issue 4631).
    static func afterRead(error: String?, unseen: String?, onScreen: Bool) -> (error: String?, unseen: String?) {
        guard let unseen, error == unseen else { return (nil, nil) }
        return onScreen ? (error, nil) : (error, unseen)
    }

    private static var alreadyBroughtUpNote: String {
        AppLocalization.string("Pulse already brought that up, so there's nothing to undo.", table: .pulse)
    }

    /// Said wherever the person is, unlike `announce`: Do it took them to
    /// the chat, so this note is the only place they learn Pulse wasn't
    /// told, on the dashboard on screen and on a far one alike.
    private static var untoldNote: String {
        AppLocalization.string("Pulse couldn't be told about this one. Tap Done once it's taken care of.", table: .pulse)
    }

    /// One request at a time per card, whichever of its buttons sent it.
    private func isBusy(_ card: PulseCard) -> Bool {
        actingCard == card.id || finishingCards.contains(card.id) || ratingCards.contains(card.id)
    }

    /// Do it was tapped and it isn't done yet (notifier issue 1234).
    @ViewBuilder private func inProgressLabel(_ card: PulseCard) -> some View {
        if let text = card.inProgressText() {
            Label(text, systemImage: "hourglass")
                .scaledFont(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func cardView(_ card: PulseCard) -> some View {
        // A card drawn from its pick (0.150.0) gets the Pulse frame: a short
        // headline, the drawing, and its actions as a bar along the bottom.
        if let look = card.look, !card.isProposal {
            lookCardView(card, look: look)
        } else {
            wordsCardView(card)
        }
    }

    private func wordsCardView(_ card: PulseCard) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            topicLine(card)
            if card.isProposal {
                // What Add puts on the phone, in the plugin's words from the change itself.
                Text(verbatim: card.proposal?.line ?? card.title)
                    .scaledFont(.body)
                    .foregroundStyle(card.isCleared ? Color.secondary : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(card.formattedNews)
                    .scaledFont(.body)
                    .strikethrough(card.doneAt != nil)
                    .foregroundStyle(card.isCleared ? Color.secondary : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                lookBody(card)
            }
            // A promise's look quotes its words already.
            if !card.quote.isEmpty, !card.isCleared, !card.drawsPromise {
                Text(verbatim: "“\(card.quote)”")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            sourceLink(card)
            whyNote(card)
            inProgressLabel(card)
            actionRow(card)
            // Put away by Wrong time, its cleared label says so already, unless it got done meanwhile.
            if card.rating == "down", let reason = PulseDownReason(rawValue: card.reason),
               !(card.isAwayForWrongTime && card.isResting) {
                Text(verbatim: reason.title)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.thinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(focusedCard == card.id ? Color.conduitAccent.opacity(0.8) : Color.white.opacity(0.14),
                              lineWidth: focusedCard == card.id ? 1.5 : 1)
        )
        // A cleared card steps back, and one in progress after Do it.
        .opacity(card.isCleared || card.isInProgress ? 0.7 : 1)
    }

    /// The Pulse frame (design D): what it's about and when, the pick's
    /// headline and its one more sentence, what the pick draws, then the
    /// actions as a full-width bar with the thumbs at its end.
    private func lookCardView(_ card: PulseCard, look: PulseLook) -> some View {
        // Each type in its own place and colour (PulseLookStyle); a cleared
        // card keeps the shape and steps back whole.
        let style = PulseLookStyle(look.body)
        return HStack(spacing: 0) {
            if style.place == .side, case let .date(day, _, _) = look.body {
                PulseDateColumn(day: day, tint: style.tint)
            }
            VStack(alignment: .leading, spacing: 0) {
                if style.place == .band {
                    lookBody(card, framed: true)
                        .padding(EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(style.tint.opacity(0.14))
                }
                VStack(alignment: .leading, spacing: 8) {
                    topicLine(card)
                    if style.place == .lead { lookBody(card, framed: true) }
                    lookWords(card, look: look, quiet: style.place == .lead)
                    if style.place == .under || style.place == .side { lookBody(card, framed: true) }
                    if !card.quote.isEmpty, !card.isCleared, !card.drawsPromise {
                        Text(verbatim: "“\(card.quote)”")
                            .scaledFont(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    sourceLink(card)
                    whyNote(card)
                    inProgressLabel(card)
                    if !card.isCleared { likeLastTimeLabel(card, untold: untoldCards.contains(card.id)) }
                    if card.isCleared {
                        HStack(spacing: 8) {
                            clearedLabel(card)
                            Spacer(minLength: 0)
                            clearedUndoButton(card)
                        }
                    } else if untoldCards.contains(card.id) {
                        Label(Self.untoldNote, systemImage: "exclamationmark.circle")
                            .scaledFont(.footnote)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if card.rating == "down", let reason = PulseDownReason(rawValue: card.reason),
                       !(card.isAwayForWrongTime && card.isResting) {
                        Text(verbatim: reason.title)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .padding(EdgeInsets(top: 12, leading: 14, bottom: 14, trailing: 14))
                if !card.isCleared, hasBarActions(card) {
                    actionBar(card)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.thinMaterial)
                if PulseLookStyle.washes(look.body) {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(style.tint.opacity(0.10))
                }
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(focusedCard == card.id ? Color.conduitAccent.opacity(0.8)
                              : PulseLookStyle.washes(look.body) ? style.tint.opacity(0.45) : Color.white.opacity(0.14),
                              lineWidth: focusedCard == card.id ? 1.5 : 1)
        )
        .opacity(card.isCleared || card.isInProgress ? 0.7 : 1)
    }

    /// The pick's headline in bold and its one more sentence under it (the
    /// card's news when the pick has no headline).
    /// `quiet`: the shape leads the card, so the headline steps down a size.
    @ViewBuilder private func lookWords(_ card: PulseCard, look: PulseLook, quiet: Bool = false) -> some View {
        Group {
            if look.line.isEmpty {
                Text(card.formattedNews)
            } else {
                Text(PulseCard.formatted(look.line, markdown: card.kind != "followup"))
            }
        }
        .scaledFont(quiet ? .subheadline.weight(.semibold) : .headline)
        .strikethrough(card.doneAt != nil)
        .foregroundStyle(card.isCleared ? Color.secondary : Color.primary)
        .fixedSize(horizontal: false, vertical: true)
        if !look.detail.isEmpty {
            Text(PulseCard.formatted(look.detail, markdown: card.kind != "followup"))
                .scaledFont(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Whether the bar has anything in it: a lone hairline otherwise. It
    /// reads the same choices `cardButtons` and `cardThumbs` draw from, so
    /// a button added there can't leave the bar out or empty (issue 2099).
    private func hasBarActions(_ card: PulseCard) -> Bool {
        card.isRatable || shownButtons(card, untold: untoldCards.contains(card.id)).any
    }

    /// The buttons a card shows beside its thumbs.
    private struct ShownButtons {
        enum DoIt { case hidden, ask(PulseLook.Action), act }
        var doIt: DoIt = .hidden
        var done = false
        var extras: [PulseLook.Action] = []
        var later = false

        var any: Bool {
            if case .hidden = doIt { return done || !extras.isEmpty || later }
            return true
        }
    }

    private func shownButtons(_ card: PulseCard, untold: Bool) -> ShownButtons {
        var shown = ShownButtons()
        // A pick's Ask takes Do it's place, with its own words (0.150.0).
        if !untold, let ask = card.look?.ask, appState.canAskFromPulseCard(card) {
            shown.doIt = .ask(ask)
        } else if !untold, appState.canActOnPulseCard(card) {
            shown.doIt = .act
        }
        shown.done = appState.canMarkPulseCardDone(card)
        shown.extras = card.look?.extraActions ?? []
        shown.later = card.look?.offersLater == true && card.dismissedAt == nil && card.doneAt == nil && canDismiss
        return shown
    }

    /// The frame's actions: each a full-width segment split by hairlines,
    /// the thumbs at the end. Too many for one row, the thumbs go to a
    /// row of their own, and past that the actions scroll.
    @ViewBuilder private func actionBar(_ card: PulseCard) -> some View {
        let untold = untoldCards.contains(card.id)
        VStack(spacing: 0) {
            Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1)
            ViewThatFits(in: .horizontal) {
                PulseBarRow {
                    cardButtons(card, untold: untold, bar: true)
                    if card.isRatable { cardThumbs(card).modifier(PulseBarDivider()) }
                }
                VStack(spacing: 0) {
                    PulseBarRow { cardButtons(card, untold: untold, bar: true) }
                    if card.isRatable {
                        Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1)
                        HStack(spacing: 0) { Spacer(minLength: 0); cardThumbs(card) }
                    }
                }
                VStack(spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) { cardButtons(card, untold: untold, bar: true) }
                    }
                    if card.isRatable {
                        Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1)
                        HStack(spacing: 0) { Spacer(minLength: 0); cardThumbs(card) }
                    }
                }
            }
            // The first segment's hairline falls outside the card.
            .padding(.leading, -1)
        }
    }

    /// What the card's pick draws under its words (0.150.0): a date, the
    /// days left, a job's runs, a promise, a status, steps or a card body.
    @ViewBuilder private func lookBody(_ card: PulseCard, framed: Bool = false) -> some View {
        if let look = card.look, look.drawsBody {
            // The whole card already steps back when cleared.
            PulseLookBody(look: look, framed: framed)
                // A card's diff, review rounds and local media are read on the
                // Hermes whose Pulse this is, another dashboard's chip's too.
                .environment(\.richCardHostDashboard, appState.pulseDashboardID)
                .environment(\.gatewayMediaFiles, appState.gatewayMediaResolver(forDashboard: appState.pulseDashboardID))
        }
    }

    /// The coloured dot and what it's about, and when.
    private func topicLine(_ card: PulseCard) -> some View {
        let tint = PulseTopicTint.color(card)
        let held = card.isHeld ? Text("For the morning brief")
            .scaledFont(.caption)
            .foregroundStyle(.secondary) : nil
        // Rewritten since because the thing it follows changed (0.150.0): when, last.
        let stamp: String? = if card.wasUpdated, let updated = card.updatedAt {
            AppLocalization.string("Updated \(PulseTopicTint.stamp(updated))")
        } else {
            card.createdAt.map { PulseTopicTint.stamp($0) }
        }
        func line(stamped: Bool, holding: Bool) -> some View {
            HStack(spacing: 6) {
                Circle()
                    .fill(tint)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(verbatim: card.heading)
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                    .accessibilityAddTraits(.isHeader)
                if stamped, let stamp {
                    Text(verbatim: "· " + stamp)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                if holding { held }
                Spacer(minLength: 0)
                if appState.explainsPulseCard(card) {
                    Button {
                        withAnimation {
                            if expandedWhy.contains(card.id) { expandedWhy.remove(card.id) } else { expandedWhy.insert(card.id) }
                        }
                    } label: {
                        Text("Why?")
                            .scaledFont(.caption.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityValue(expandedWhy.contains(card.id)
                        ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))
                    .accessibilityHint(AppLocalization.string("Shows why Pulse brought this up", table: .pulse))
                }
            }
        }
        // When a large text size or a narrow card leaves no room beside the
        // topic, a held card's "For the morning brief" goes on its own line
        // under it, then the time too, rather than breaking mid-word.
        return ViewThatFits(in: .horizontal) {
            line(stamped: true, holding: true)
            if held != nil {
                VStack(alignment: .leading, spacing: 2) {
                    line(stamped: true, holding: false)
                    held
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                line(stamped: false, holding: false)
                if let stamp {
                    Text(verbatim: stamp)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                held
            }
        }
    }

    /// Why Pulse brought the card up, once "Why?" is tapped: its reason,
    /// what Pulse looked at first (0.96.0), and what Pulse learned played in
    /// it (0.84.0).
    @ViewBuilder private func whyNote(_ card: PulseCard) -> some View {
        if expandedWhy.contains(card.id), appState.explainsPulseCard(card) {
            VStack(alignment: .leading, spacing: 8) {
                if appState.explainsPulseCardReason(card) {
                    // A card back after a Do it that stalled says so in the app's language.
                    Text(verbatim: card.backText() ?? card.why)
                }
                if appState.pulseLooksFirst, let looked = card.lookedText {
                    Text(verbatim: looked)
                }
                if appState.pulseExplainsLearning, let learned = card.learned {
                    PulseLearnedLine(preference: learned)
                }
            }
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary))
        }
    }

    /// Where it came from, a tap away: its chat, or the Kanban task whose
    /// worker it came from, which Hermes won't reopen as a chat.
    @ViewBuilder private func sourceLink(_ card: PulseCard) -> some View {
        if let report = FeedReportTarget.pulseSubject(card.subject) {
            reportLink(report)
        }
        if appState.pulseCardHasChat(card) {
            chatLink(card)
        } else if let task = appState.pulseCardTask(card) {
            taskLink(card, task: task)
        }
    }

    /// A card's report over the page, only while the page still shows that
    /// dashboard's Pulse and no later tap took over (as openFarTask).
    private func openReport(_ report: FeedReportTarget) {
        let visit = self.visit
        let dashboard = appState.pulseDashboardID
        reportRequest += 1
        let request = reportRequest
        Task { @MainActor in
            // No && here: its autoclosures aren't main-actor isolated.
            let stillWanted = { @MainActor () -> Bool in
                guard request == reportRequest, isOnScreen(in: visit) else { return false }
                return appState.pulseDashboardID == dashboard
            }
            do {
                guard let row = try await appState.readPulseFeedReport(report, on: dashboard), stillWanted() else { return }
                appState.presentedFeedReport = row
            } catch is CancellationError {
                return
            } catch {
                guard stillWanted() else { return }
                showError(AppLocalization.string("Couldn't open the report: \(FeedsListModel.describe(error))"))
            }
        }
    }

    /// The Inbox feed report it's about (plugin 0.260.0), opened over the
    /// page from the Hermes whose Pulse this is.
    private func reportLink(_ report: FeedReportTarget) -> some View {
        Button {
            openReport(report)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "tray.full")
                Text(verbatim: AppLocalization.string("Open Report", table: .pulse))
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .scaledFont(.caption2.weight(.semibold))
            }
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityHint(Text(AppLocalization.string("Opens the report from your Inbox feeds", table: .pulse)))
        .accessibilityIdentifier("pulse.card.report")
    }

    /// The Kanban task, opened in Tasks, where it can be unblocked or run again.
    private func taskLink(_ card: PulseCard, task: String) -> some View {
        Button {
            let dashboard = appState.pulseDashboardID
            // Another dashboard's Pulse shown in place: its task opens here,
            // on its own board through its kept connection, with no switch.
            if let dashboard, let store = appState.farPulseTaskStore(for: dashboard) {
                openFarTask(task, on: dashboard, in: store)
                return
            }
            // One whose connection was let go: its task opens there.
            Task { if await appState.switchForFarPulseStep(for: dashboard) { appState.openPulseCardTask(card) } }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "checklist")
                Text(verbatim: AppLocalization.string("Kanban task \(task)", table: .pulse))
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .scaledFont(.caption2.weight(.semibold))
            }
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityHint(Text(AppLocalization.string("Opens the task on the board", table: .pulse)))
        .accessibilityIdentifier("pulse.card.task")
    }

    /// Another combined dashboard's task, opened over the page on its own
    /// board: shown only while the page still shows that dashboard's Pulse.
    private func openFarTask(_ taskID: String, on dashboard: UUID, in store: KanbanStore) {
        let visit = self.visit
        // Only the last tap's task shows: an earlier, slower lookup drops.
        farTaskRequest += 1
        let request = farTaskRequest
        Task {
            do {
                let task = try await appState.findFarPulseTask(taskID, in: store)
                guard request == farTaskRequest, isOnScreen(in: visit),
                      appState.pulseDashboardID == dashboard else { return }
                farTask = FarPulseTaskSheet(dashboardID: dashboard, store: store, task: task)
            } catch is CancellationError {
                return
            } catch {
                guard request == farTaskRequest, isOnScreen(in: visit),
                      appState.pulseDashboardID == dashboard else { return }
                showError(UserFacingError.message(for: error))
            }
        }
    }

    /// The chat it came from, a tap away.
    private func chatLink(_ card: PulseCard) -> some View {
        Button {
            // Another dashboard's Pulse: its chat opens in place, on its
            // own dashboard, with no switch while it's kept connected.
            let dashboard = appState.pulseDashboardID
            if appState.openFarPulseCardChat(card, for: dashboard) { return }
            Task { if await appState.switchForFarPulseStep(for: dashboard) { appState.openPulseCardChat(card) } }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left")
                Text(verbatim: card.chatTitle.isEmpty ? AppLocalization.string("Open the chat", table: .pulse) : card.chatTitle)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .scaledFont(.caption2.weight(.semibold))
            }
            .scaledFont(.footnote)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
    }

    /// Do it goes where it last got a card like this done (notifier 0.235.0):
    /// the line saying so, when that isn't where it would go anyway and the
    /// card shows Do it.
    @ViewBuilder private func likeLastTimeLabel(_ card: PulseCard, untold: Bool) -> some View {
        if case .hidden = shownButtons(card, untold: untold).doIt {
            EmptyView()
        } else if let line = appState.readingPulseRuntime({ appState.pulseDoItLikeLastTime(card) }) {
            Label(line, systemImage: "arrow.uturn.right")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Do it and Done on the left, the thumbs on the right; for a cleared
    /// card, what happened to it and Undo. A suggestion has its own.
    @ViewBuilder private func actionRow(_ card: PulseCard) -> some View {
        if card.isProposal {
            proposalRow(card)
        } else if card.isCleared {
            HStack(spacing: 8) {
                clearedLabel(card)
                Spacer(minLength: 0)
                clearedUndoButton(card)
            }
        } else {
            let untold = untoldCards.contains(card.id)
            VStack(alignment: .leading, spacing: 8) {
                likeLastTimeLabel(card, untold: untold)
                // Do it opened the chat but Pulse wasn't told to check it:
                // the note asks for Done, so Done stays.
                if untold {
                    Label(Self.untoldNote, systemImage: "exclamationmark.circle")
                        .scaledFont(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // One row when it fits; with three buttons on a narrow phone
                // (375 pt), a pick's extra buttons or large text, the thumbs
                // go below and the buttons scroll sideways. Labels stay on
                // one line either way (PulseActionStyle).
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        cardButtons(card, untold: untold)
                        Spacer(minLength: 0)
                        cardThumbs(card)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) { cardButtons(card, untold: untold) }
                        }
                        if card.isRatable {
                            HStack(spacing: 8) { cardThumbs(card) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func cardButtons(_ card: PulseCard, untold: Bool, bar: Bool = false) -> some View {
        let shown = shownButtons(card, untold: untold)
        switch shown.doIt {
        case .ask(let ask): doItButton(card, ask: ask, bar: bar)
        case .act: doItButton(card, bar: bar)
        case .hidden: EmptyView()
        }
        if case .hidden = shown.doIt {
            EmptyView()
        } else {
            backgroundButton(card)
                .modifier(PulseActionStyle(bar: bar, prominent: false, tint: .conduitAccent))
        }
        if shown.done { doneButton(card, bar: bar) }
        ForEach(Array(shown.extras.enumerated()), id: \.offset) { _, action in
            pickActionButton(action, bar: bar)
        }
        if shown.later { laterButton(card, bar: bar) }
    }

    @ViewBuilder
    private func backgroundButton(_ card: PulseCard) -> some View {
        if let offer = card.background, let owner = feedOwner,
                  offer.profile == (card.profile.isEmpty ? page?.profile : card.profile) {
            let action = card.look?.ask?.label ?? AppLocalization.string("Do it")
            Button {
                backgroundStep(BackgroundReview(card: card.id, offer: offer, owner: owner, visit: visit, action: action))
            } label: {
                Label(AppLocalization.string("Background task…", table: .pulse), systemImage: "rectangle.stack")
            }
            .accessibilityLabel(Text(verbatim: action + " · " + AppLocalization.string("Background task", table: .pulse)))
            .disabled(backgroundRequest != nil || actingCard != nil || isBusy(card))
        }
    }

    @ViewBuilder
    private func cardThumbs(_ card: PulseCard) -> some View {
        if card.isRatable {
            thumb(card, up: true)
            thumb(card, up: false)
        }
    }

    private func clearedLabel(_ card: PulseCard) -> some View {
        // One Pulse put away because its day changed isn't done: no green check.
        Label(card.clearedTitle, systemImage: card.isResting ? "clock" : card.isPutAwayByCalendar ? "calendar" : "checkmark.circle.fill")
            .scaledFont(.footnote.weight(.semibold))
            .foregroundStyle(card.isResting || card.isPutAwayByCalendar ? Color.secondary : Color.green)
    }

    /// Puts a swiped-away card back, or takes Done off: Undo, too, on one
    /// marked done while it rested, which leaves it put away.
    @ViewBuilder private func clearedUndoButton(_ card: PulseCard) -> some View {
        if card.isResting, canDismiss {
            Button {
                Haptics.selection()
                dismiss(card, false)
            } label: {
                Text(AppLocalization.string("Put back"))
                    .scaledFont(.footnote.weight(.medium))
            }
            .buttonStyle(.borderless)
            .disabled(isBusy(card))
            .accessibilityHint(Text(AppLocalization.string("Puts the card back on the list", table: .pulse)))
        } else if card.doneAt != nil, appState.pulsePlugin.reports(PulseClient.doneCapability) {
            Button {
                Haptics.selection()
                markDone(card, false)
            } label: {
                Text(AppLocalization.string("Undo"))
                    .scaledFont(.footnote.weight(.medium))
            }
            .buttonStyle(.borderless)
            .disabled(isBusy(card))
            .accessibilityLabel(Text(AppLocalization.string("Undo Done", table: .pulse)))
            .accessibilityHint(Text(card.undoDoneHint))
            .accessibilityIdentifier("pulse.card.undo-done")
        }
    }

    // MARK: Suggestions

    /// A suggestion's row (0.98.0): Add and Not now while it waits, then
    /// where it stands, with Undo once it's on the phone.
    @ViewBuilder private func proposalRow(_ card: PulseCard) -> some View {
        if let proposal = card.proposal {
            if proposal.state == .waiting {
                // Side by side, or one over the other at large text, each
                // label on one line.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        addButton(card, proposal)
                        proposalNotNowButton(card)
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        addButton(card, proposal)
                        proposalNotNowButton(card)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        proposalStateLabel(proposal)
                        Spacer(minLength: 0)
                        if proposal.canUndo {
                            Button {
                                Haptics.selection()
                                undoCard = card
                            } label: {
                                Text(AppLocalization.string("Undo"))
                                    .scaledFont(.footnote.weight(.medium))
                            }
                            .buttonStyle(.borderless)
                            .disabled(isBusy(card))
                            .accessibilityHint(Text(proposal.isEvent
                                ? AppLocalization.string("Removes it from your calendar", table: .pulse)
                                : AppLocalization.string("Removes it from your reminders", table: .pulse)))
                            .accessibilityIdentifier("pulse.card.proposal-undo")
                        }
                    }
                    if !proposal.note.isEmpty, proposal.state == .failed || proposal.state == .changed {
                        Text(verbatim: proposal.note)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    /// A suggestion's Not now: it won't be added, for good.
    private func proposalNotNowButton(_ card: PulseCard) -> some View {
        Button {
            Haptics.light()
            dismissProposal(card)
        } label: {
            Text(AppLocalization.string("Not now"))
                .scaledFont(.footnote.weight(.semibold))
        }
        .modifier(PulseActionStyle(bar: false, prominent: false, tint: .gray))
        .disabled(isBusy(card))
        .accessibilityHint(Text(AppLocalization.string("Pulse won't add it", table: .pulse)))
        .accessibilityIdentifier("pulse.card.proposal-not-now")
    }

    private func addButton(_ card: PulseCard, _ proposal: PulseProposal) -> some View {
        Button {
            Haptics.selection()
            addProposal(card)
        } label: {
            // The icon's colour is set outright, as Do it's is.
            Label {
                Text(AppLocalization.string("Add"))
            } icon: {
                Image(systemName: proposal.isEvent ? "calendar.badge.plus" : "plus.circle")
                    .foregroundStyle(.white)
            }
            .scaledFont(.footnote.weight(.semibold))
        }
        .modifier(PulseActionStyle(bar: false, prominent: true, tint: .conduitAccent))
        .accessibilityHint(Text(proposal.isEvent ? AppLocalization.string("Adds it to your calendar", table: .pulse)
                                                 : AppLocalization.string("Adds it to your reminders", table: .pulse)))
        .disabled(isBusy(card))
        .accessibilityIdentifier("pulse.card.proposal-add")
    }

    /// Where a suggestion stands, once it's no longer waiting.
    private func proposalStateLabel(_ proposal: PulseProposal) -> some View {
        HStack(spacing: 6) {
            if proposal.isInFlight {
                // Its text already says Adding… or Removing….
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: Self.proposalSymbol(proposal.state))
                    .foregroundStyle(Self.proposalTint(proposal.state))
                    .accessibilityHidden(true)
            }
            Text(verbatim: proposal.stateText)
                .foregroundStyle(proposal.canUndo ? Color.green : Color.secondary)
        }
        .scaledFont(.footnote.weight(.semibold))
        .accessibilityElement(children: .combine)
    }

    private static func proposalSymbol(_ state: PulseProposal.State) -> String {
        switch state {
        case .added, .changed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle"
        case .expired: return "clock"
        case .removed: return "arrow.uturn.backward.circle"
        default: return "xmark.circle"
        }
    }

    private static func proposalTint(_ state: PulseProposal.State) -> Color {
        switch state {
        case .added, .changed: return .green
        case .failed: return .orange
        default: return .secondary
        }
    }

    /// Do it, or a pick's Ask (`ask`, 0.150.0): the same chat, with the
    /// pick's words in the composer to change before sending. For a card
    /// from no chat, a long press picks where it goes this once: a new
    /// chat or a bot's Bot Chat (`pulseDoItBotChoices`); for a card from a
    /// chat, with a plugin that follows Do it elsewhere (0.228.0, issue
    /// 3827), its own chat too, first, unless it's a scheduled job's run,
    /// which takes no messages (issue 5522).
    private func doItButton(_ card: PulseCard, ask: PulseLook.Action? = nil, bar: Bool = false) -> some View {
        let (bots, ownChat): ([BotProfile], Bool) = appState.readingPulseRuntime {
            let hasChat = appState.pulseCardHasChat(card)
            guard !hasChat || appState.pulseDoItGoesPast(chatOf: card) else { return ([], false) }
            return (appState.pulseDoItBotChoices, hasChat && !card.isFromScheduledRun)
        }
        let (bot, opensOwn) = appState.readingPulseRuntime {
            (appState.pulseDoItBot(for: card), appState.pulseDoItOpensOwnChat(card))
        }
        return Button {
            doIt(card, ask: ask)
        } label: {
            // The icon's colour is set outright: in a prominent button a
            // Label's icon can take the tint, which is the button's own fill,
            // and vanish, leaving the title alone at the right.
            Label {
                Text(verbatim: ask?.label ?? AppLocalization.string("Do it"))
            } icon: {
                Image(systemName: "arrow.right.circle")
                    .foregroundStyle(bar ? Color.conduitAccent : .white)
            }
            .scaledFont(bar ? .subheadline.weight(.semibold) : .footnote.weight(.semibold))
        }
        .modifier(PulseActionStyle(bar: bar, prominent: true, tint: .conduitAccent))
        .conduitContextMenu(when: !bots.isEmpty || ownChat || card.background != nil) {
            Section(AppLocalization.string("Do it in", table: .pulse)) {
                if ownChat {
                    Button {
                        doIt(card, ask: ask, in: .ownChat)
                    } label: {
                        Label(card.chatTitle.isEmpty ? AppLocalization.string("Its chat", table: .pulse) : card.chatTitle,
                              systemImage: "bubble.left")
                    }
                }
                Button {
                    doIt(card, ask: ask, in: .newChat)
                } label: {
                    Label(AppLocalization.string("New chat"), systemImage: "square.and.pencil")
                }
                backgroundButton(card)
                ForEach(bots, id: \.name) { choice in
                    Button {
                        doIt(card, ask: ask, in: .bot(choice.name))
                    } label: {
                        Label(choice.displayLabel, systemImage: "person.crop.circle")
                    }
                }
            }
        }
        .accessibilityHint(Text(ask != nil
            ? (opensOwn
                ? AppLocalization.string("Opens the chat with these words to edit before sending", table: .pulse)
                : bot.map { AppLocalization.string("Opens \($0.displayLabel)'s Bot Chat with these words to edit before sending", table: .pulse) }
                    ?? AppLocalization.string("Opens a new chat with these words to edit before sending", table: .pulse))
            : (opensOwn
                ? AppLocalization.string("Opens the chat with this reminder ready to send", table: .pulse)
                : bot.map { AppLocalization.string("Opens \($0.displayLabel)'s Bot Chat with this reminder ready to send", table: .pulse) }
                    ?? AppLocalization.string("Opens a new chat with this reminder ready to send", table: .pulse))))
        .disabled(actingCard != nil || isBusy(card))
        .accessibilityIdentifier("pulse.card.do-it")
    }

    /// Do it's tap, or a pick from its long press (`picked`): opens the
    /// chat, then tells Pulse, naming a bot's Bot Chat it opened so Pulse's
    /// check reads it there.
    private func doIt(_ card: PulseCard, ask: PulseLook.Action?, in picked: PulseDoItTarget? = nil) {
        Haptics.selection()
        if let refusal = appState.readingPulseRuntime({ appState.pulseNewChatRefusal(for: card, in: picked) }) {
            showError(refusal)
            return
        }
        let bot = appState.readingPulseRuntime { appState.pulseDoItBot(for: card, in: picked) }
        let failure = appState.readingPulseRuntime({ appState.pulseDoItOpensOwnChat(card, in: picked) })
            ? AppLocalization.string("Couldn't open that chat. Try again.")
            : bot.map { AppLocalization.string("Could not open \($0.displayLabel)'s Bot Chat.") }
                ?? AppLocalization.string("Couldn't start a new chat. Check your connection and try again.")
        let dashboard = appState.pulseDashboardID
        let client = self.client
        actingCard = card.id
        Task {
            // A newer step on another dashboard's card with the same id keeps its mark.
            defer { if appState.pulseDashboardID == dashboard, actingCard == card.id { actingCard = nil } }
            // Told as its own Pulse says: its chat covering the page takes
            // the page back to the one on screen's.
            let tells = appState.canMarkPulseCardDone(card) && appState.pulsePlugin.reports(PulseClient.actedCapability)
            let opened: PulseDoItOpened?
            // Another dashboard's Pulse: the card's chat, the Bot Chat Do
            // it goes to, or a new chat made there, opens in place; only a
            // dashboard whose connection was let go switches.
            switch await appState.doFarPulseCard(card, words: ask?.value, in: picked, for: dashboard) {
            case .opened(let far):
                // Its chat is up over the page, which shows the one on
                // screen's Pulse again: Pulse is told on its own dashboard.
                // Cleared now, not by the defer after acted: the page shows
                // the one on screen's Pulse, where a card of the same id
                // would show this one's step (#3265's review).
                if actingCard == card.id { actingCard = nil }
                if tells {
                    do {
                        try await client.acted(card: card.id, chat: far.chat, newChat: far.newChat)
                    } catch {
                        // Said, not marked: the page shows the one on
                        // screen's Pulse by now, where the orange note
                        // would land on another card of the same id. The
                        // card stays on its own Pulse with its Done button.
                        // Said wherever they are (untoldNote).
                        AccessibilityNotification.Announcement(Self.untoldNote).post()
                    }
                }
                return
            case .failed(let said):
                // What went wrong there, when more than the page's own line says.
                if let said {
                    if appState.pulseDashboardID == dashboard { showError(said) }
                    return
                }
                opened = nil
            case .notInPlace:
                guard await appState.switchForFarPulseStep(for: dashboard) else { return }
                opened = await appState.doPulseCard(card, words: ask?.value, in: picked)
            }
            guard appState.pulseDashboardID == dashboard else { return }
            guard let opened else {
                showError(failure)
                return
            }
            if errorMessage == failure { errorMessage = nil }
            let chat = opened.chat
            // Pulse reads the chat once Hermes has answered and marks the card done itself.
            // Only a card Pulse can mark done, with a Done button to fall back on.
            if tells {
                do {
                    try await client.acted(card: card.id, chat: chat, newChat: opened.newChat)
                    guard appState.pulseDashboardID == dashboard else { return }
                    untoldCards.remove(card.id)
                    // Never before the card came up on the host's clock, which may run ahead.
                    let tapped = max(Date(), card.createdAt ?? .distantPast)
                    tappedHere[card.id] = (tapped, card.createdAt)
                    if let index = page?.cards.firstIndex(where: { $0.id == card.id }), let shown = page?.cards[index] {
                        withAnimation(ConduitMotion.ease(reduceMotion: UIAccessibility.isReduceMotionEnabled)) {
                            page?.cards[index] = shown.withTapHere(tapped)
                        }
                    }
                } catch {
                    guard appState.pulseDashboardID == dashboard else { return }
                    untoldCards.insert(card.id)
                    // Said wherever they are (untoldNote), not by announce.
                    AccessibilityNotification.Announcement(Self.untoldNote).post()
                }
            }
        }
    }

    /// A pick's Open (its link) or Draft (its message, to share or copy).
    @ViewBuilder private func pickActionButton(_ action: PulseLook.Action, bar: Bool = false) -> some View {
        switch action.does {
        case .open:
            if let url = action.url {
                Button {
                    Haptics.selection()
                    openURL(url)
                } label: {
                    Text(verbatim: action.label)
                        .scaledFont(bar ? .subheadline.weight(.semibold) : .footnote.weight(.semibold))
                }
                .modifier(PulseActionStyle(bar: bar, prominent: false, tint: .conduitAccent))
            }
        case .draft:
            ShareLink(item: action.value) {
                Text(verbatim: action.label)
                    .scaledFont(bar ? .subheadline.weight(.semibold) : .footnote.weight(.semibold))
            }
            .modifier(PulseActionStyle(bar: bar, prominent: false, tint: .conduitAccent))
        case .ask, .done, .later:
            EmptyView()
        }
    }

    /// A pick's Later: Not now, as the card's swipe offers it.
    private func laterButton(_ card: PulseCard, bar: Bool = false) -> some View {
        Button {
            guard !isBusy(card) else { return }
            Haptics.light()
            if canChooseRest {
                restCard = card
            } else {
                dismiss(card, true)
            }
        } label: {
            Text(AppLocalization.string("Not now"))
                .scaledFont(bar ? .subheadline.weight(.semibold) : .footnote.weight(.semibold))
        }
        .modifier(PulseActionStyle(bar: bar, prominent: false, tint: .gray))
        .disabled(isBusy(card))
    }

    private func doneButton(_ card: PulseCard, bar: Bool = false) -> some View {
        Button {
            Haptics.selection()
            markDone(card, true)
        } label: {
            Label(AppLocalization.string("Done"), systemImage: "checkmark.circle")
                .scaledFont(bar ? .subheadline.weight(.semibold) : .footnote.weight(.semibold))
        }
        .modifier(PulseActionStyle(bar: bar, prominent: false, tint: .conduitAccent))
        .accessibilityHint(Text(card.isFound
            ? AppLocalization.string("Tells Pulse this is taken care of, so the next report knows it's done", table: .pulse)
            : AppLocalization.string("Tells Pulse this is taken care of, so it stops checking on it", table: .pulse)))
        .disabled(isBusy(card))
        .accessibilityIdentifier("pulse.card.done")
    }

    private func thumb(_ card: PulseCard, up: Bool) -> some View {
        let chosen = card.rating == (up ? "up" : "down")
        return Button {
            Haptics.selection()
            if up || !appState.asksPulseDownReason(card) { rate(card, up: up, reason: nil) } else { reasonCard = card }
        } label: {
            Image(systemName: up ? (chosen ? "hand.thumbsup.fill" : "hand.thumbsup")
                                 : (chosen ? "hand.thumbsdown.fill" : "hand.thumbsdown"))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(chosen ? Color.conduitAccent : Color.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(isBusy(card))
        .accessibilityLabel(up ? AppLocalization.string("Useful", table: .pulse) : AppLocalization.string("Not useful", table: .pulse))
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    // MARK: Actions

    /// `visit` is the one the read belongs to, taken where the tap or the
    /// page's task began, never here: a card action's reload starts only
    /// once the plugin answers, perhaps after the page hid, and a visit
    /// read then would be the new one (issue 2686). A read that lands
    /// after its visit ended marks nothing seen.
    private func load(in visit: UUID) async {
        let dashboard = appState.pulseDashboardID
        let started = Date()
        await appState.readyShownPulseRuntime()
        guard appState.pulseDashboardID == dashboard else { return }
        do {
            let readOwner = appState.readingPulseRuntime { appState.currentDashboardRuntimeOwner() }
            let loaded = try await client.feed(proposals: appState.pulseSuggests, looks: appState.pulseLooks)
            guard appState.pulseDashboardID == dashboard, Self.showsRead(started: started, shownStarted: shownReadStart) else { return }
            shownReadStart = started
            var shown = loaded
            shown.cards = loaded.cards.map { card in
                guard let tap = tappedHere[card.id], tap.createdAt == card.createdAt else { return card }
                return card.withTapHere(tap.at)
            }
            feedOwner = readOwner
            page = shown
            // The read has the brief line marks confirmed before it started.
            briefLineMarks = briefLineMarks.filter { Self.keepsLineMark(confirmedAt: $0.value.at, readStarted: started) }
            if isOnScreen(in: visit) { newCards = Self.newCards(newCards, after: loaded.cards) }
            loadError = nil
            // A refusal the person hasn't seen yet stays for their next look;
            // the first read they're on screen for marks it seen.
            (errorMessage, unseenRefusal) = Self.afterRead(
                error: errorMessage, unseen: unseenRefusal,
                onScreen: Self.announces(shown: isShown, tabShown: isTabShown, sceneActive: appState.isSceneActive))
            learnedNote = nil
            appState.readingPulseRuntime { appState.applyPulseFeed(loaded) }
            if let request = appState.pulseOpenRequest, isOnScreen(in: visit) { focus(request) }
            // Hidden or backgrounded meanwhile (a card action's reload isn't
            // cancelled by that): nothing was seen.
            // Checked again once the plugin answers: left meanwhile, the dot
            // keeps its count until the next visit's read settles it.
            if !Task.isCancelled, isOnScreen(in: visit), loaded.unseen > 0, (try? await client.markSeen(nil, proposals: appState.pulseSuggests)) != nil,
               !Task.isCancelled, isOnScreen(in: visit), appState.pulseDashboardID == dashboard {
                appState.readingPulseRuntime { appState.pulseUnseen = 0 }
            }
        } catch {
            // Cancelled for a load that follows (the plugin answered): that one says how it went.
            guard appState.pulseDashboardID == dashboard, !(Task.isCancelled && UserFacingError.isCancellation(error)) else { return }
            if page == nil { loadError = PulseRefusal.message(for: error) }
        }
    }

    private func focus(_ request: PulseOpenRequest) {
        appState.pulseOpenRequest = nil
        guard let card = request.card else { return }
        focusedCard = card
        expandedWhy.insert(card)
        // A card a folded brief brought opens that brief while it's focused
        // (briefRows), and the brief folds again once the card is handled.
    }

    private struct BackgroundReview: Identifiable {
        let id = UUID()
        let card: Int
        let offer: PulseBackground
        let owner: AppState.DashboardRuntimeOwner
        let visit: UUID
        let action: String
        var text = ""
        var token = ""
    }

    private func backgroundStep(_ review: BackgroundReview, confirm: String? = nil) {
        guard backgroundRequest == nil else { return }
        let request = UUID()
        backgroundRequest = request
        let target = client
        Task { @MainActor in
            defer { if backgroundRequest == request { backgroundRequest = nil } }
            @MainActor func current() -> Bool {
                guard backgroundRequest == request, isVisible, isOnScreen(in: review.visit),
                      appState.pulseDashboardID == review.owner.dashboardID,
                      let card = page?.cards.first(where: { $0.id == review.card }),
                      !card.isCleared, card.background == review.offer else { return false }
                return appState.readingPulseRuntime { appState.ownsDashboardRuntime(review.owner) }
            }
            guard current() else { return }
            do {
                let answer = try await review.offer.read(target, card: review.card, confirm: confirm)
                guard current() else { return }
                switch answer {
                case let .review(text, token):
                    var next = review
                    next.text = text
                    next.token = token
                    backgroundReview = next
                case .task(let ref):
                    backgroundNote = AppLocalization.string("Check Work for this task.", table: .pulse)
                        + " " + review.offer.profile + " · " + ref
                }
            } catch {
                guard current() else { return }
                backgroundNote = confirm == nil
                    ? AppLocalization.string("Cannot review this task. Refresh Pulse and check that the bot has Work enabled.", table: .pulse)
                    : AppLocalization.string("Start unconfirmed. Check Work before doing this another way.", table: .pulse)
            }
        }
    }

    private func rate(_ card: PulseCard, up: Bool, reason: PulseDownReason?) {
        ratingCards.insert(card.id)
        let dashboard = appState.pulseDashboardID
        let client = self.client
        let visit = self.visit
        Task {
            // Another dashboard shown meanwhile cleared it, and may own that id now.
            defer { if appState.pulseDashboardID == dashboard { ratingCards.remove(card.id) } }
            do {
                let rated = try await client.rate(card: card.id, up: up, reason: reason)
                guard appState.pulseDashboardID == dashboard else { return }
                let now = Date()
                if let index = page?.cards.firstIndex(where: { $0.id == card.id }) {
                    page?.cards[index].rating = up ? "up" : "down"
                    page?.cards[index].reason = reason?.rawValue ?? ""
                    page?.cards[index].ratedAt = now
                }
                if !up, reason == .wrongTime, let back = rated.restUntil {
                    // Wrong time put it away until a better time: it moves as Not now's does, with Undo.
                    withAnimation(ConduitMotion.ease(reduceMotion: UIAccessibility.isReduceMotionEnabled)) {
                        if let index = page?.cards.firstIndex(where: { $0.id == card.id }) {
                            page?.cards[index].dismissedAt = now
                            page?.cards[index].restUntil = back
                        }
                        if focusedCard == card.id { focusedCard = nil; voiceOverCard = nil }
                    }
                    showUndo(.dismissed, card: card.id, back: back, visit: visit)
                }
                errorMessage = nil
                learnedNote = rated.lessons.isEmpty ? nil
                    : AppLocalization.string("Pulse learned: \(rated.lessons.map(\.text).joined(separator: "; "))", table: .pulse)
            } catch {
                guard appState.pulseDashboardID == dashboard else { return }
                showError(PulseRefusal.message(for: error))
            }
        }
    }

    /// Quiet for today (Pulse keeps to itself until midnight; a longer
    /// spell already set stays), or End quiet time; the page then shows it.
    private func quiet(_ on: Bool) {
        guard !quieting else { return }
        quieting = true
        Haptics.light()
        let dashboard = appState.pulseDashboardID
        let visit = self.visit
        let client = self.client
        Task {
            defer { quieting = false }
            do {
                let until: Any = on ? "today" as Any : NSNull() as Any
                _ = try await client.update(["quiet_until": until])
                guard appState.pulseDashboardID == dashboard else { return }
                Haptics.success()
                await load(in: visit)
            } catch {
                guard appState.pulseDashboardID == dashboard else { return }
                errorMessage = PulseRefusal.message(for: error)
                Haptics.error()
            }
        }
    }

    /// Not now (or Put back): off the list into Done and cleared, nothing
    /// learned, for 30 minutes or until later today, tomorrow or next week when asked; the
    /// card moves at once.
    private func dismiss(_ card: PulseCard, _ dismissed: Bool, until: PulseRest? = nil) {
        finishingCards.insert(card.id)
        let dashboard = appState.pulseDashboardID
        let client = self.client
        let visit = self.visit
        Task {
            defer { if appState.pulseDashboardID == dashboard { finishingCards.remove(card.id) } }
            do {
                let answer = try await client.dismiss(card: card.id, dismissed: dismissed, until: until)
                guard appState.pulseDashboardID == dashboard else { return }
                guard answer.changed else { return await load(in: visit) }
                withAnimation(ConduitMotion.ease(reduceMotion: UIAccessibility.isReduceMotionEnabled)) {
                    if let index = page?.cards.firstIndex(where: { $0.id == card.id }) {
                        page?.cards[index].dismissedAt = dismissed ? Date() : nil
                        page?.cards[index].restUntil = dismissed ? answer.restUntil : nil
                    }
                    if focusedCard == card.id, dismissed { focusedCard = nil; voiceOverCard = nil }
                    if !dismissed { unfold(card) }
                }
                if dismissed { showUndo(.dismissed, card: card.id, back: answer.restUntil, rest: until, visit: visit) }
                errorMessage = nil
            } catch {
                guard appState.pulseDashboardID == dashboard else { return }
                showError(PulseRefusal.message(for: error))
            }
        }
    }

    /// A card put back open with Undo or Put back: the brief that brought
    /// it, folded since, opens to show it (AppState.unfoldPulseCard).
    private func unfold(_ card: PulseCard) {
        guard let cards = page?.cards, let brief = PulseLayout(cards: cards).brief(bringing: card.id) else { return }
        appState.readingPulseRuntime { appState.unfoldPulseCard(card.id, in: brief.id) }
    }

    /// Done (or Undo) on a follow-up card: the promise closes or comes
    /// back; the card shows it at once.
    private func markDone(_ card: PulseCard, _ done: Bool) {
        finishingCards.insert(card.id)
        let dashboard = appState.pulseDashboardID
        let client = self.client
        let visit = self.visit
        Task {
            defer { if appState.pulseDashboardID == dashboard { finishingCards.remove(card.id) } }
            do {
                let changed = try await client.markDone(card: card.id, done: done)
                guard appState.pulseDashboardID == dashboard else { return }
                // The plugin had nothing to change (the card or its item is
                // gone): show what it has instead.
                guard changed else { return await load(in: visit) }
                if let index = page?.cards.firstIndex(where: { $0.id == card.id }) {
                    page?.cards[index].doneAt = done ? Date() : nil
                    page?.cards[index].doneBy = done ? "user" : ""
                }
                // Handled like Not now: it folds with the rest (Undo brings it back).
                if done, focusedCard == card.id { focusedCard = nil; voiceOverCard = nil }
                if !done { unfold(card) }
                if done {
                    untoldCards.remove(card.id)
                    showUndo(.done, card: card.id, visit: visit)
                }
                errorMessage = nil
            } catch {
                guard appState.pulseDashboardID == dashboard else { return }
                showError(PulseRefusal.message(for: error))
            }
        }
    }

    /// A brief's lines as marked here since the feed was read.
    private func briefLines(_ lines: [PulseBriefLine], in card: PulseCard) -> [PulseBriefLine] {
        lines.map { line in
            guard let item = line.item, let marked = briefLineMarks["\(card.id):\(item)"] else { return line }
            var line = line
            line.mark = marked.mark
            return line
        }
    }

    /// Done, Not now or Undo on a brief's line about a remembered item
    /// (plugin 0.253.0): the line shows it at once, and the feed is read
    /// again for how it stands.
    private func markBriefLine(_ card: PulseCard, _ line: PulseBriefLine, _ mark: PulseBriefLine.Mark?) {
        guard let item = line.item, markingLines[item] == nil else { return }
        let request = UUID()
        markingLines[item] = request
        let key = "\(card.id):\(item)"
        let dashboard = appState.pulseDashboardID
        let client = self.client
        let visit = self.visit
        Task {
            defer { if markingLines[item] == request { markingLines[item] = nil } }
            do {
                let changed = try await client.markBriefLine(card: card.id, item: item, mark: mark)
                guard appState.pulseDashboardID == dashboard else { return }
                // Shown until a feed read that started after it lands (load).
                if changed { briefLineMarks[key] = BriefLineMark(mark: mark, at: Date()) }
                errorMessage = nil
                await load(in: visit)
            } catch {
                guard appState.pulseDashboardID == dashboard else { return }
                showError(PulseRefusal.message(for: error))
            }
        }
    }

    /// Add on a suggestion (0.98.0): the plugin asks the phone for it from
    /// what it kept, and this phone applies it without its own change card
    /// (AppState.applyPulseApproval); the card then shows how it went.
    private func addProposal(_ card: PulseCard) {
        changeProposal(card, undo: false)
    }

    /// Undo on an added suggestion, once the dialog said Remove: the plugin
    /// asks the phone to delete it, which this phone does as it did the add.
    private func undoProposal(_ card: PulseCard) {
        changeProposal(card, undo: true)
    }

    private func changeProposal(_ card: PulseCard, undo: Bool) {
        guard let proposal = card.proposal else { return }
        finishingCards.insert(card.id)
        keptCards.insert(card.id)
        let dashboard = appState.pulseDashboardID
        let client = self.client
        let visit = self.visit
        Task {
            defer { if appState.pulseDashboardID == dashboard { finishingCards.remove(card.id) } }
            // Another dashboard's Pulse shown in place: its own Hermes is
            // asked, with no switch, and this phone applies the change when
            // it shares with that Hermes.
            guard appState.pulseStepStands(on: dashboard) else { return }
            // The sharing the tap was made in: turned off before the answer
            // comes, the tap applies nothing here.
            let sharing = appState.phoneSync.sharingSession
            do {
                let answer = try await (undo ? client.undoProposal(proposal.id) : client.addProposal(proposal.id))
                guard appState.pulseDashboardID == dashboard else { return }
                setProposal(answer, on: card.id)
                errorMessage = nil
                guard let change = undo ? answer.undoID : answer.changeID else {
                    announce(answer.stateText)
                    return
                }
                let outcome = await appState.applyPulseApproval(change, kind: proposal.phoneChangeKind(undo: undo), sharing: sharing,
                                                                from: dashboard)
                guard appState.pulseDashboardID == dashboard else { return }
                await load(in: visit)
                guard appState.pulseDashboardID == dashboard,
                      let settled = page?.cards.first(where: { $0.id == card.id })?.proposal else { return }
                if !settled.isInFlight {
                    announce(settled.stateText)
                } else if outcome == .off {
                    // This phone never gets it: the device sharing the calendar does.
                    showError(AppLocalization.string(
                        "This iPhone doesn't share its calendar with Hermes, so the change waits for a device that does.", table: .pulse))
                } else if outcome != .synced {
                    // Still Adding… because this phone's pass didn't get the change, not just slow.
                    showError(AppLocalization.string(
                        "This iPhone couldn't get the change from Hermes yet. Conduit tries again the next time it syncs with Hermes.", table: .pulse))
                }
                // Synced and still Adding…: the label says so, and the next load settles it.
            } catch {
                guard appState.pulseDashboardID == dashboard else { return }
                // Where it stands now: added from another device, expired, …
                // Loaded first: a load clears the page's error.
                await load(in: visit)
                guard appState.pulseDashboardID == dashboard else { return }
                showError(PulseRefusal.message(for: error))
            }
        }
    }

    /// Not now on a suggestion: it won't be added, for good, and the card
    /// goes to Done and cleared.
    private func dismissProposal(_ card: PulseCard) {
        guard let proposal = card.proposal else { return }
        finishingCards.insert(card.id)
        let dashboard = appState.pulseDashboardID
        let client = self.client
        let visit = self.visit
        Task {
            defer { if appState.pulseDashboardID == dashboard { finishingCards.remove(card.id) } }
            do {
                let answer = try await client.dismissProposal(proposal.id)
                guard appState.pulseDashboardID == dashboard else { return }
                withAnimation(ConduitMotion.ease(reduceMotion: UIAccessibility.isReduceMotionEnabled)) {
                    setProposal(answer, on: card.id)
                    if let index = page?.cards.firstIndex(where: { $0.id == card.id }) {
                        page?.cards[index].dismissedAt = Date()
                    }
                    if focusedCard == card.id { focusedCard = nil; voiceOverCard = nil }
                }
                announce(answer.stateText)
                errorMessage = nil
            } catch {
                guard appState.pulseDashboardID == dashboard else { return }
                // Loaded first: a load clears the page's error.
                await load(in: visit)
                guard appState.pulseDashboardID == dashboard else { return }
                showError(PulseRefusal.message(for: error))
            }
        }
    }

    private func setProposal(_ proposal: PulseProposal, on card: Int) {
        guard let index = page?.cards.firstIndex(where: { $0.id == card }) else { return }
        page?.cards[index].proposal = proposal
    }
}

/// The Undo bar's last Done or Not now.
struct PulseUndo: Equatable {
    /// ``asked``: something added with + (its remembered item's id in ``card``).
    enum Action { case done, dismissed, asked }

    let id = UUID()
    let card: Int
    let action: Action
    let message: String
}

/// A card's colour by what it's about, and when it came, as the card says it.
enum PulseTopicTint {
    static func color(_ card: PulseCard) -> Color {
        card.isNoticed ? color(topic: card.topic) : .conduitAccent
    }

    /// A report item's colour by its topic (a card's, or a left-out item's kind).
    static func color(topic: String) -> Color {
        switch topic {
        case "commitment", "promise", "follow-up": return .conduitAccent
        case "date", "reminder": return .blue
        case "watch": return .purple
        case "intention", "interest": return .teal
        case "fact": return .green
        case "deadline": return .orange
        case "next": return .indigo
        case "prep": return .cyan
        default: return .secondary
        }
    }

    /// The time for today's, else the weekday and time.
    static func stamp(_ date: Date, now: Date = Date()) -> String {
        if Calendar.current.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}

private extension View {
    /// Not now: a swipe in the list (a right click on a Mac), a long press
    /// in a wide window's columns, which have no swipe.
    @ViewBuilder
    func pulseNotNow<Menu: View>(wide: Bool, @ViewBuilder _ menu: () -> Menu) -> some View {
        if wide {
            contextMenu { menu() }
        } else {
            swipeActions(edge: .trailing, allowsFullSwipe: true) { menu() }
                .macSwipeActionsMenu { menu() }
        }
    }

    /// A Pulse screen row: no list chrome, the cards' own spacing.
    func pulseRow(top: CGFloat = 6, bottom: CGFloat = 6) -> some View {
        listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: top, leading: 16, bottom: bottom, trailing: 16))
    }
}

/// What learning holds about one thing (0.84.0): what it's about, then
/// which way it moves things, how strongly and the votes behind it.
struct PulseLearnedLine: View {
    let preference: PulsePreference
    /// Under a "What Pulse learned" heading, as on a card's Why?.
    var headed = true

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if headed {
                Label {
                    Text("What Pulse learned")
                } icon: {
                    Image(systemName: "sparkles")
                }
                .scaledFont(.caption.weight(.semibold))
            }
            Text(verbatim: preference.subject)
                .foregroundStyle(.primary)
            Text(verbatim: preference.detail)
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

/// What Pulse learned: each kind's loudness, what learning holds with Reset
/// and Start over (0.84.0), and the lessons ratings and resets made, each
/// with Undo.
struct PulseLearnedSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    /// The Pulse page's visit, read at a tap and handed back with
    /// `onChange`, so the page's reload belongs to the visit of the tap.
    let currentVisit: () -> UUID
    let onChange: (UUID) -> Void

    @State private var learned: PulseLearned?
    @State private var errorMessage: String?
    @State private var working = false
    @State private var confirmsStartOver = false

    private var client: PulseClient { appState.shownPulseClient }
    /// A plugin that learns from thumbs, Do it and Done (0.81.1): thumbs no longer move the levels.
    private var learns: Bool { appState.pulsePlugin.reports(PulseClient.learnsCapability) }

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                if let learned {
                    ConduitSettingsSection(title: AppLocalization.string("How Pulse tells you", table: .pulse), symbol: "bell.badge", tint: .conduitAccent) {
                        ForEach(learned.levels.keys.sorted(), id: \.self) { kind in
                            ConduitMenuPicker(
                                value: learned.levels[kind] ?? .push,
                                choices: PulseLevel.allCases.map { (id: $0, title: $0.title) },
                                onSelect: { level in setLevel(level, for: kind) }
                            ) {
                                Text(verbatim: PulseCardKind.name(kind)).foregroundStyle(.secondary)
                            }
                            .disabled(working)
                        }
                        Text(verbatim: PulseLearned.levelsFooter(learns: learns))
                            .settingsCaption()
                    }
                    if appState.pulseExplainsLearning {
                        preferencesSection(learned)
                    }
                    ConduitSettingsSection(title: AppLocalization.string("Learned from your ratings", table: .pulse), symbol: "hand.thumbsup", tint: .blue) {
                        if learned.lessons.isEmpty {
                            Text(verbatim: PulseLearned.noLessons(learns: learns))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(learned.lessons) { lesson in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: lesson.text)
                                    if let cause = lesson.causeText {
                                        Text(verbatim: cause)
                                            .scaledFont(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 8)
                                Button(AppLocalization.string("Undo")) { undo(lesson) }
                                    .buttonStyle(.settings)
                                    .disabled(working)
                                    .accessibilityLabel(Text(AppLocalization.string("Undo: \(lesson.text)", table: .pulse)))
                            }
                        }
                    }
                } else if let errorMessage {
                    Text(verbatim: errorMessage).foregroundStyle(.red)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
                if learned != nil, let errorMessage {
                    Text(verbatim: errorMessage)
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .navigationTitle(Text("What Pulse learned"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
            .confirmationDialog(
                AppLocalization.string("Forget everything Pulse learned?", table: .pulse),
                isPresented: $confirmsStartOver,
                titleVisibility: .visible
            ) {
                Button(AppLocalization.string("Forget everything", table: .pulse), role: .destructive) { reset(nil) }
            } message: {
                Text("Pulse forgets what your thumbs, Do it and Done taught it so far and learns again from what you do next. The levels you set and the lessons from your reasons stay, and Undo takes it back.")
            }
            .task(id: appState.pulseDashboardID) {
                // Another dashboard's: nothing of the last one stays to be reset or undone.
                learned = nil
                errorMessage = nil
                confirmsStartOver = false
                await load()
            }
        }
        .foldAwareDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    /// What learning holds, strongest first, each with Reset (but the lean
    /// over Pulse's cards in general, which only Start over forgets).
    private func preferencesSection(_ learned: PulseLearned) -> some View {
        ConduitSettingsSection(title: AppLocalization.string("From your thumbs, Do it and Done", table: .pulse), symbol: "sparkles", tint: .purple) {
            if learned.preferences.isEmpty {
                Text(verbatim: PulseLearned.noPreferences)
                    .foregroundStyle(.secondary)
            }
            ForEach(learned.preferences) { preference in
                HStack {
                    PulseLearnedLine(preference: preference, headed: false)
                    Spacer(minLength: 8)
                    if preference.canReset {
                        Button(AppLocalization.string("Reset")) { reset(preference) }
                            .buttonStyle(.settings)
                            .disabled(working)
                            .accessibilityLabel(Text(AppLocalization.string("Reset what Pulse learned: \(preference.subject)", table: .pulse)))
                            .accessibilityHint(Text(AppLocalization.string("Pulse forgets what it learned about this", table: .pulse)))
                    }
                }
            }
            if !learned.preferences.isEmpty {
                Button(AppLocalization.string("Start over"), role: .destructive) { confirmsStartOver = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .disabled(working)
                    .accessibilityIdentifier("pulse.learned.start-over")
            }
            Text("Reset makes Pulse forget what it learned about one of these, and Start over forgets all of it. Undo takes either back, under Learned from your ratings.")
                .settingsCaption()
        }
    }

    private func load() async {
        let dashboard = appState.pulseDashboardID
        let client = self.client
        do {
            let loaded = try await client.learned()
            guard appState.pulseDashboardID == dashboard else { return }
            learned = loaded
            errorMessage = nil
        } catch {
            guard appState.pulseDashboardID == dashboard else { return }
            errorMessage = PulseRefusal.message(for: error)
        }
    }

    private func setLevel(_ level: PulseLevel, for kind: String) {
        run { client in try await client.setLevel(level, for: kind) }
    }

    private func undo(_ lesson: PulseLesson) {
        run { client in try await client.undo(lesson: lesson.id) }
    }

    /// Forgets one thing learning holds, or everything for nil.
    private func reset(_ preference: PulsePreference?) {
        run { client in try await client.reset(preference) }
    }

    /// The step runs against the dashboard that was active when it was
    /// asked for, not whichever is active once the task starts.
    private func run(_ step: @escaping @MainActor (PulseClient) async throws -> PulseLearned) {
        working = true
        let dashboard = appState.pulseDashboardID
        let visit = currentVisit()
        let client = self.client
        Task {
            defer { working = false }
            do {
                let result = try await step(client)
                guard appState.pulseDashboardID == dashboard else { return }
                learned = result
                errorMessage = nil
                onChange(visit)
            } catch {
                guard appState.pulseDashboardID == dashboard else { return }
                errorMessage = PulseRefusal.message(for: error)
            }
        }
    }
}

/// The Pulse screen's +: something for Pulse to bring up later, as
/// "@pulse bring this up Friday" does in a chat (0.227.0, notifier issue
/// 1274). Pulse keeps it as one of its reminders and brings it up then,
/// with its card and a notification.
struct PulseAskSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    /// The Pulse page's visit, read at Add and handed back with the item.
    let currentVisit: () -> UUID
    /// Added: its remembered item's id and when it comes up.
    let onAdded: (Int, Date, UUID) -> Void

    @State private var what = ""
    @State private var at = PulseAskSheet.tomorrowMorning()
    @State private var adding = false
    @State private var errorMessage: String?
    @FocusState private var focused: Bool

    /// The plugin's limit (pulse_asks.TEXT_LIMIT).
    static let limit = 300

    private var client: PulseClient { appState.shownPulseClient }
    private var trimmed: String { what.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                SettingsCard {
                    TextField(AppLocalization.string("What should Pulse bring up?", table: .pulse), text: $what, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($focused)
                        .accessibilityIdentifier("pulse.add.what")
                    Divider()
                    DatePicker(AppLocalization.string("When to bring it up", table: .pulse), selection: $at, in: Date()...,
                               displayedComponents: [.date, .hourAndMinute])
                        .accessibilityIdentifier("pulse.add.when")
                }
                Text("Pulse reminds you then, with a card and a notification, unless it's done by then. You can also say @pulse in any chat.")
                    .settingsCaption()
                    .padding(.horizontal, 4)
                if let errorMessage {
                    Text(verbatim: errorMessage)
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .navigationTitle(Text(AppLocalization.string("Add to Pulse", table: .pulse)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    // Added once asked: Cancel waits for the answer, so nothing is added unseen.
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                        .disabled(adding)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLocalization.string("Add")) { add() }
                        .disabled(trimmed.isEmpty || trimmed.unicodeScalars.count > Self.limit || adding)
                        .accessibilityIdentifier("pulse.add.save")
                }
            }
            .onAppear { focused = true }
        }
        .foldAwareDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(adding)
    }

    private func add() {
        let visit = currentVisit()
        let text = trimmed
        let when = at
        // The Pulse it was asked of: another one shown meanwhile drops the answer.
        let dashboard = appState.pulseDashboardID
        let client = client
        adding = true
        errorMessage = nil
        Task {
            defer { adding = false }
            do {
                let id = try await client.ask(what: text, at: when)
                guard appState.pulseDashboardID == dashboard else { return }
                Haptics.success()
                dismiss()
                onAdded(id, when, visit)
            } catch {
                guard appState.pulseDashboardID == dashboard else { return }
                errorMessage = PulseRefusal.message(for: error)
            }
        }
    }

    /// Tomorrow at 9:00, the time "@pulse" uses when none is said.
    static func tomorrowMorning(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }

    /// "Friday at 09:00" style, in the app's language.
    static func whenText(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated).hour().minute()
            .locale(AppLocalization.formattingLocale))
    }
}

/// What Pulse left out (0.84.0): what the latest reports, and from 0.88.0
/// the latest look ahead, considered and didn't bring up, and why, what
/// learning or the user's own rules kept out first, each with Bring it up,
/// which makes it a card on the Pulse screen.
struct PulseLeftOutSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    /// The Pulse page's visit, read at Bring it up and handed back with
    /// the card, so the page's reload belongs to the visit of the tap.
    let currentVisit: () -> UUID
    /// A card was made of one: the Pulse screen shows it.
    let onBroughtUp: (Int, UUID) -> Void

    @State private var entries: [PulseLeftOut]?
    @State private var errorMessage: String?
    @State private var bringing: Int?

    private var client: PulseClient { appState.shownPulseClient }

    var body: some View {
        NavigationStack {
            SettingsDetailContainer {
                if let entries {
                    let kept = entries.filter(\.isKeptOut)
                    let reported = entries.filter { !$0.isKeptOut && !$0.isLookAhead }
                    let lookedAhead = entries.filter { !$0.isKeptOut && $0.isLookAhead }
                    if entries.isEmpty {
                        SettingsCard {
                            Text("Nothing left out lately.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !kept.isEmpty {
                        ConduitSettingsSection(title: AppLocalization.string("Kept out by what you taught Pulse", table: .pulse), symbol: "hand.raised", tint: .purple) {
                            ForEach(kept) { entry in row(entry) }
                        }
                    }
                    if !reported.isEmpty {
                        ConduitSettingsSection(title: AppLocalization.string("Left out of the report", table: .pulse), symbol: "doc.text", tint: .conduitAccent) {
                            ForEach(reported) { entry in row(entry) }
                        }
                    }
                    if !lookedAhead.isEmpty {
                        ConduitSettingsSection(title: AppLocalization.string("Left out of the look ahead", table: .pulse), symbol: "binoculars", tint: .blue) {
                            ForEach(lookedAhead) { entry in row(entry) }
                        }
                    }
                    footer
                        .settingsCaption()
                        .padding(.horizontal, 4)
                } else if let errorMessage {
                    Text(verbatim: errorMessage).foregroundStyle(.red)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
                if entries != nil, let errorMessage {
                    Text(verbatim: errorMessage)
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .navigationTitle(Text("What Pulse left out"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                }
            }
            .task(id: appState.pulseDashboardID) {
                entries = nil
                errorMessage = nil
                await load()
            }
        }
        .foldAwareDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var footer: some View {
        if entries?.contains(where: \.isLookAhead) == true {
            Text("From the latest reports and look ahead. Bring it up makes it a card on the Pulse screen, without a notification, and what you do with it teaches Pulse about things like it.")
        } else {
            Text("From the latest reports. Bring it up makes it a card on the Pulse screen, without a notification, and what you do with it teaches Pulse about things like it.")
        }
    }

    private func row(_ entry: PulseLeftOut) -> some View {
        let tint = PulseTopicTint.color(topic: entry.kind)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(tint)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(verbatim: PulseCardKind.topic(entry.kind))
                    .scaledFont(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                if let created = entry.createdAt {
                    Text(verbatim: "· " + PulseTopicTint.stamp(created))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(verbatim: entry.text)
                .fixedSize(horizontal: false, vertical: true)
            if !entry.chatTitle.isEmpty {
                Label {
                    Text(verbatim: entry.chatTitle)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "bubble.left")
                }
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
            }
            Text(verbatim: entry.reason)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // What learning held against it, for one learning kept out.
            if entry.decision == "quieted", let learned = entry.learned {
                PulseLearnedLine(preference: learned)
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer(minLength: 0)
                if entry.cardID != nil {
                    Label(AppLocalization.string("On the Pulse screen", table: .pulse), systemImage: "checkmark.circle.fill")
                        .scaledFont(.footnote.weight(.semibold))
                        .foregroundStyle(.green)
                } else {
                    Button {
                        Haptics.selection()
                        bringUp(entry)
                    } label: {
                        Label(AppLocalization.string("Bring it up", table: .pulse), systemImage: "arrow.up.circle")
                            .scaledFont(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.conduitAccent)
                    .disabled(bringing != nil)
                    .accessibilityLabel(Text(AppLocalization.string("Bring it up: \(entry.text)", table: .pulse)))
                    .accessibilityHint(Text(AppLocalization.string("Makes it a card on the Pulse screen", table: .pulse)))
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private func load() async {
        let dashboard = appState.pulseDashboardID
        do {
            let loaded = try await client.leftOut()
            guard appState.pulseDashboardID == dashboard else { return }
            entries = loaded
            errorMessage = nil
        } catch {
            guard appState.pulseDashboardID == dashboard else { return }
            errorMessage = PulseRefusal.message(for: error)
        }
    }

    private func bringUp(_ entry: PulseLeftOut) {
        bringing = entry.id
        let dashboard = appState.pulseDashboardID
        let visit = currentVisit()
        let client = self.client
        Task {
            defer { bringing = nil }
            do {
                let card = try await client.bringUp(entry.id)
                guard appState.pulseDashboardID == dashboard else { return }
                if let index = entries?.firstIndex(where: { $0.id == entry.id }) {
                    entries?[index].cardID = card.id
                }
                errorMessage = nil
                Haptics.success()
                onBroughtUp(card.id, visit)
            } catch {
                guard appState.pulseDashboardID == dashboard else { return }
                if PulseRefusal(error: error)?.code == "invalid" {
                    // It came up meanwhile, or the journal let it go: the list as it is now.
                    await load()
                    errorMessage = AppLocalization.string("Pulse no longer has that one.", table: .pulse)
                } else {
                    errorMessage = PulseRefusal.message(for: error)
                }
                Haptics.error()
            }
        }
    }
}

/// A Pulse card's action: a small pill in a card of words, a full-width
/// segment of the bar in the Pulse frame (design D).
/// A card's button. Its label stays on one line at its own width: a row
/// that can't hold its buttons that way is laid out another way by its
/// ViewThatFits, never squeezed until a word breaks ("Do / ne" beside Do it
/// and Not now, which an HStack offering each button an equal share did).
/// Off the bar it's a pill Pulse draws itself (`PulsePillButtonStyle`):
/// iOS's bordered buttons set a Label's icon apart from its title, and at
/// its one-line width dropped Done's title altogether (#2688).
struct PulseActionStyle: ViewModifier {
    let bar: Bool
    let prominent: Bool
    let tint: Color

    func body(content: Content) -> some View {
        if bar {
            content
                .buttonStyle(PulseBarButtonStyle(prominent: prominent, tint: tint))
                .modifier(PulseBarDivider())
        } else {
            content
                .buttonStyle(PulsePillButtonStyle(prominent: prominent, tint: tint))
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// A card's pill button: icon and title side by side, centred, on one line,
/// filled with the tint when prominent and tinted lightly otherwise.
struct PulsePillButtonStyle: ButtonStyle {
    let prominent: Bool
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(PulsePillLabelStyle())
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(prominent ? Color.white : (tint == .gray ? Color.secondary : tint))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(minHeight: 32)
            .background(Capsule(style: .continuous).fill(prominent ? tint : tint.opacity(tint == .gray ? 0.2 : 0.18)))
            .contentShape(Capsule(style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : (isEnabled ? 1 : 0.4))
    }
}

/// A pill's Label: its icon just before its title.
struct PulsePillLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon
            configuration.title
        }
    }
}

/// One segment of the Pulse frame's bar: its label on one line, as wide as
/// `PulseBarRow` makes it, 44 pt tall.
struct PulseBarButtonStyle: ButtonStyle {
    let prominent: Bool
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(PulsePillLabelStyle())
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(prominent ? tint : (tint == .gray ? Color.secondary : Color.primary.opacity(0.85)))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .background(configuration.isPressed ? Color.primary.opacity(0.08) : Color.clear)
            .opacity(isEnabled ? 1 : 0.4)
    }
}

/// The hairline before each segment of the bar.
struct PulseBarDivider: ViewModifier {
    func body(content: Content) -> some View {
        content.overlay(alignment: .leading) {
            Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 1)
        }
    }
}

/// The Pulse frame's bar: each segment at its one-line width, and what's
/// left shared by the segments that stretch (the thumbs keep their 44 pt).
/// Its ideal width is the segments' together, so the bar's ViewThatFits
/// moves on to the next layout when they don't fit, rather than an HStack's
/// equal shares squeezing a long label below its width.
struct PulseBarRow: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideals = subviews.map { $0.sizeThatFits(.unspecified) }
        let width = ideals.reduce(0) { $0 + $1.width }
        let height = ideals.map(\.height).max() ?? 0
        guard let offered = proposal.width, offered.isFinite else { return CGSize(width: width, height: height) }
        return CGSize(width: max(width, offered), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        let stretches = zip(subviews, widths).map { subview, ideal in
            subview.sizeThatFits(ProposedViewSize(width: .infinity, height: nil)).width > ideal + 0.5
        }
        let stretching = stretches.filter { $0 }.count
        let spare = stretching > 0 ? max(0, bounds.width - widths.reduce(0, +)) / CGFloat(stretching) : 0
        var x = bounds.minX
        for (index, subview) in subviews.enumerated() {
            let width = widths[index] + (stretches[index] ? spare : 0)
            subview.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}

/// A card's id, for `PulseColumnsLayout` to keep each card's column.
private struct PulseCardKey: LayoutValueKey {
    static let defaultValue = 0
}

/// Pulse's cards in columns on a wide window (desktop issue 1060), each in
/// its order into the shortest column so far (`PulseColumns.pack`). Where
/// each goes is settled when the cards or the width change, so opening a
/// card's Why? never moves the cards after it.
struct PulseColumnsLayout: Layout {
    var count: Int
    var spacing: CGFloat

    struct Cache {
        var ids: [Int] = []
        var width: CGFloat = -1
        var count = 0
        var columns: [Int] = []
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }
    func updateCache(_ cache: inout Cache, subviews: Subviews) {}

    private func columnWidth(_ width: CGFloat) -> CGFloat {
        max(0, (width - spacing * CGFloat(count - 1)) / CGFloat(max(1, count)))
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews, _ cache: inout Cache) -> (columns: [Int], heights: [CGFloat]) {
        let column = columnWidth(width)
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: column, height: nil)).height }
        let ids = subviews.map { $0[PulseCardKey.self] }
        if cache.ids != ids || cache.count != count || abs(cache.width - width) > 0.5 || cache.columns.count != subviews.count {
            cache = Cache(ids: ids, width: width, count: count, columns: PulseColumns.pack(heights, count: count, spacing: spacing))
        }
        // Never past the last column, whatever the cache held.
        return (cache.columns.map { min($0, max(1, count) - 1) }, heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width ?? 600
        let (columns, heights) = arrange(width, subviews, &cache)
        var used = Array(repeating: CGFloat(0), count: max(1, count))
        for (index, column) in columns.enumerated() { used[column] += heights[index] + spacing }
        return CGSize(width: width, height: max(0, (used.max() ?? 0) - spacing))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let (columns, heights) = arrange(bounds.width, subviews, &cache)
        let column = columnWidth(bounds.width)
        var y = Array(repeating: bounds.minY, count: max(1, count))
        for index in subviews.indices {
            let at = columns[index]
            subviews[index].place(at: CGPoint(x: bounds.minX + CGFloat(at) * (column + spacing), y: y[at]),
                                  anchor: .topLeading, proposal: ProposedViewSize(width: column, height: heights[index]))
            y[at] += heights[index] + spacing
        }
    }
}

/// A brief line's mark made on this screen (nil: taken off with Undo).
private struct BriefLineMark: Equatable {
    let mark: PulseBriefLine.Mark?
    /// When the plugin confirmed it.
    let at: Date
}
