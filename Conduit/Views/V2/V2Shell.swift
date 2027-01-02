//
//  V2Shell.swift
//  Conduit
//
//  Conduit V2's navigation shell: tabs (Bots, Sessions, Tasks, Settings,
//  and Pulse or Artifacts for whoever adds them), in the order the user
//  keeps them (`V2TabLayout`), in place of the sessions drawer. It is new presentation over the same
//  AppState: the open conversation is still AppState's one active session,
//  and `showSidebar` keeps meaning "the chat is covered", which here is
//  "no conversation is pushed on the visible tab". Everything that already
//  uncovers the chat (a notification, a widget, a row tap) therefore pushes
//  the conversation, and everything that asks for the sessions list pops it.
//

import Combine
import SwiftUI
import os

/// The shell's destinations. Pulse and Artifacts are pages of Bots and
/// Sessions until the user makes them tabs (Settings > Appearance > Tabs).
enum V2Tab: String, Identifiable, Hashable {
    /// The tab an opened conversation is pushed in. A plain session opened
    /// over Bots (a notification, a widget, a Shortcut) still goes to
    /// Sessions; only a bot's own chats, and chats opened from a page in
    /// Bots, stay in Bots.
    /// A chat opened from a page pushed in Bots (Pulse, Artifacts) stays
    /// there too, so Back returns to that page.
    /// A chat opened from a page that is a tab (Pulse, Artifacts) stays in
    /// that tab the same way; `fromPageTab` is false for a chat that is an
    /// ordinary one whatever shows (a new chat out of a room).
    static func conversationTab(selected: V2Tab, isBotsChat: Bool, fromBotsPage: Bool = false, fromPageTab: Bool = true) -> V2Tab {
        if selected.isPage { return fromPageTab ? selected : .chats }
        return selected == .bots && (isBotsChat || fromBotsPage) ? .bots : .chats
    }

    case chats
    case tasks
    case bots
    case settings
    case pulse
    case artifacts
    case inbox
    /// Live Pages (PagesClient): a page of its own, holding no chats.
    case pages
    /// Places (V2PlacesPage): Studio, Pulse, Artifacts, Inbox and Live
    /// Pages in one page, each showing what's in it (Eric 2026-12-15).
    case places
    /// Studio's films as a tab of their own, for someone who lives in
    /// Studio; otherwise they open from Places.
    case studio
    case code
    case pinnedBot

    /// A page made a tab: its root is the page, and a chat opened from it
    /// is pushed over it.
    var isPage: Bool { self == .pulse || self == .artifacts || self == .inbox || self == .places }

    /// The tabs a chat can be pushed in.
    static let chatTabs: [V2Tab] = [.chats, .bots, .pulse, .artifacts, .inbox, .places]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chats: return AppLocalization.string("Sessions")
        case .tasks: return AppLocalization.string("Tasks")
        case .bots: return AppLocalization.string("Bots")
        case .settings: return AppLocalization.string("Settings")
        case .pulse: return AppLocalization.string("Pulse")
        case .artifacts: return AppLocalization.string("Artifacts")
        case .inbox: return AppLocalization.string("Inbox")
        case .pages: return AppLocalization.string("Live Pages")
        case .places: return AppLocalization.string("Places")
        case .studio: return AppLocalization.string("Studio")
        case .code: return AppLocalization.string("Code", table: .chat)
        case .pinnedBot: return AppLocalization.string("Pinned Bot")
        }
    }

    var symbol: String {
        switch self {
        case .chats: return "bubble.left.and.bubble.right"
        case .tasks: return "checklist"
        case .bots: return "person.2"
        case .settings: return "slider.horizontal.3"
        case .pulse: return "waveform.path.ecg"
        case .artifacts: return "square.grid.2x2"
        case .inbox: return "tray.full"
        case .pages: return "macwindow"
        case .places: return "circle.grid.2x2"
        case .studio: return "film.stack"
        case .code: return "terminal"
        case .pinnedBot: return "face.smiling"
        }
    }

    /// Custom template vector asset used in place of `symbol` when present.
    var customImageName: String? {
        self == .pinnedBot ? "PinnedBotTabIcon" : nil
    }
}

/// Renders a tab's glyph (either its custom template vector asset or SF Symbol)
/// with consistent optical sizing across the capsule bar, Duo strip, sheets and menus.
struct V2TabGlyph: View {
    let tab: V2Tab
    var size: CGFloat = 19
    var weight: Font.Weight = .semibold

    var body: some View {
        if let assetName = tab.customImageName {
            Image(decorative: assetName)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: size + 3, height: size + 3)
        } else {
            Image(systemName: tab.symbol)
                .font(.system(size: size, weight: weight))
                .conduitFixedGlyph()
        }
    }
}

/// Screens pushed inside a tab.
enum V2Route: Hashable {
    /// The open conversation (AppState's active session or room).
    case conversation
    /// A project's page, its sessions drawn as a tree.
    case project(ProjectSummary)
    /// What the active profile's chats produced (Chats bar).
    case artifacts
    /// The Pulse screen (Chats bar): its cards and ratings.
    case pulse
    /// The Hermes scheduled-job Inbox (`gateway/session_inbox.py`).
    case inbox
    /// Live Pages (Chats bar and Bots Home): the pages Hermes keeps.
    case pages

    static func == (lhs: V2Route, rhs: V2Route) -> Bool {
        switch (lhs, rhs) {
        case (.conversation, .conversation): return true
        case (.artifacts, .artifacts): return true
        case (.pulse, .pulse): return true
        case (.inbox, .inbox): return true
        case (.pages, .pages): return true
        case let (.project(left), .project(right)): return left.id == right.id
        default: return false
        }
    }

    func hash(into hasher: inout Hasher) {
        switch self {
        case .conversation:
            hasher.combine(0)
        case .project(let project):
            hasher.combine(1)
            hasher.combine(project.id)
        case .artifacts:
            hasher.combine(2)
        case .pulse:
            hasher.combine(3)
        case .inbox:
            hasher.combine(4)
        case .pages:
            hasher.combine(5)
        }
    }
}

/// What the shell hands its tabs: the profile switch (with its slide) and
/// where content stands in one.
///
/// Equal when the values are: the shell rebuilds `pickProfile` and
/// `showScheduledRuns` on every render, and a closure never compares equal,
/// so without this every AppState publish would redraw every view that
/// reads the context, the hidden tabs included. Every copy of a closure
/// does the same thing.
/// Values go in `Values`, whose equality is synthesized, so a new one is
/// compared without anyone remembering to.
struct V2ShellContext: Equatable {
    struct Values: Equatable {
        var contentFaded = false
        /// How far content sits off center during a profile switch: it
        /// leaves toward one side and the new profile's arrives from the
        /// other, following the strip (`V2ProfileSwitchContent`).
        var contentShift: CGFloat = 0
        /// False while this tab sits hidden behind the selected one (the
        /// capsule bar keeps visited tabs alive), so its polling can stop.
        var isTabActive = true
        /// True while a screen is pushed over this tab's root (a chat, a
        /// project page), so the root's backdrop can hold still under it.
        var isRootCovered = false
        /// True on a wide iPad window, where Chats and Bots show their list
        /// beside the open chat (`V2SplitLayout`).
        var isSplit = false
        /// True on a window wide enough to split, whether or not the user
        /// hid the list (`V2ChatListPreference`): the chat offers the
        /// list's toggle.
        var canSplit = false
        /// A Duo half open as a book (issue 3593): the list shows beside
        /// the chat whatever the user's toggle, and a chat's panel takes
        /// the list's half rather than opening as a sheet.
        var listBesideByFold = false
        /// The halves either side of the crease while the list is set
        /// aside for a chat's panel: the chat's column then spans the
        /// shell from its leading edge, so they're the chat screen's too.
        var foldHalves: WindowFold.Halves?
        /// The window has a Duo's side status strip (`V2StatusStrip`): a
        /// page pushed over a tab's root lays its toolbar out in it.
        var hasStatusStrip = false
        /// That strip is on the trailing side, where a page's trailing
        /// toolbar buttons stand (the Duo's is).
        var statusStripIsTrailing = false
        /// Split, with a chat open beside this tab's list.
        var hasChatBeside = false
        /// The tab's list column shows chat rows: its list or a project's
        /// page is on top (`V2SplitLayout.showsChatRows`).
        var showsChatRows = true
        /// That chat shows its own voice button (a group room has none),
        /// so the list column leaves voice to it.
        var hasChatVoiceBeside = false
        /// A switch picked from the profile strip is under way, from the
        /// first tap's fade-out until the switch is over.
        var isPickingProfile = false
        /// Split, Settings shows in this tab's chat column over its chat,
        /// which stays mounted and active underneath.
        var isChatCovered = false
    }

    // Contexts are equal by `values`: the closures never count as a change.
    @EqualityIgnored var pickProfile: (String) -> Void = { _ in }
    /// A pick from under the All chip: All goes off as the switch goes
    /// ahead (and during a call, only once the user accepts).
    @EqualityIgnored var pickProfileLeavingAll: (String) -> Void = { _ in }
    /// Drops a profile tap kept for after the running switch: a later tap
    /// on All decides instead.
    @EqualityIgnored var dropQueuedProfilePick: () -> Void = {}
    /// Opens Chats filtered to Scheduled, where cron runs are listed.
    @EqualityIgnored var showScheduledRuns: () -> Void = {}
    /// Pushes a project's page over the Chats list, only while nothing is
    /// pushed there yet: Projects opening the only project it lists.
    @EqualityIgnored var openOnlyProject: (ProjectSummary) -> Void = { _ in }
    var values = Values()

    var contentFaded: Bool {
        get { values.contentFaded }
        set { values.contentFaded = newValue }
    }

    var contentShift: CGFloat {
        get { values.contentShift }
        set { values.contentShift = newValue }
    }

    var isTabActive: Bool {
        get { values.isTabActive }
        set { values.isTabActive = newValue }
    }

    var isRootCovered: Bool {
        get { values.isRootCovered }
        set { values.isRootCovered = newValue }
    }

    var isChatCovered: Bool {
        get { values.isChatCovered }
        set { values.isChatCovered = newValue }
    }

    /// A chat's own keyboard shortcuts (⌘., ⌃⌘S, ⌥⌘A) reach it: its tab
    /// shows and Settings doesn't cover it (KeyboardShortcuts.swift).
    var chatTakesKeys: Bool { isTabActive && !isChatCovered }

    var listBesideByFold: Bool { values.listBesideByFold }
    var foldHalves: WindowFold.Halves? { values.foldHalves }
    var hasStatusStrip: Bool { values.hasStatusStrip }

    /// A page standing as its tab's root keeps the strip's tabs beside it,
    /// on a trailing strip (`V2StatusStrip.pageToolbarFolds`): its toolbar
    /// folds to two buttons.
    var foldsPageToolbar: Bool {
        V2StatusStrip.pageToolbarFolds(trailingStrip: values.statusStripIsTrailing, isSplit: isSplit, isRootCovered: isRootCovered)
    }

    var isSplit: Bool {
        get { values.isSplit }
        set { values.isSplit = newValue }
    }

    var canSplit: Bool {
        get { values.canSplit }
        set { values.canSplit = newValue }
    }

    var hasChatBeside: Bool {
        get { values.hasChatBeside }
        set { values.hasChatBeside = newValue }
    }

    var showsChatRows: Bool {
        get { values.showsChatRows }
        set { values.showsChatRows = newValue }
    }

    var hasChatVoiceBeside: Bool {
        get { values.hasChatVoiceBeside }
        set { values.hasChatVoiceBeside = newValue }
    }

    var isPickingProfile: Bool {
        get { values.isPickingProfile }
        set { values.isPickingProfile = newValue }
    }
}

private struct V2ShellContextKey: EnvironmentKey {
    static let defaultValue = V2ShellContext()
}

extension EnvironmentValues {
    var v2Shell: V2ShellContext {
        get { self[V2ShellContextKey.self] }
        set { self[V2ShellContextKey.self] = newValue }
    }
}

/// AppState's changes, passed on to a tab's root list only while it shows.
/// Every publish redraws whatever follows AppState, and the Chats list
/// walks the whole catalog to draw (the default profile holds nearly every
/// cron run), so a list kept under a pushed chat cost the chat frames on
/// every update. Hidden, the list waits; shown again, it draws once with
/// everything it missed. Beside a chat (a wide iPad), the list shows but
/// draws at most a few times a second, so a streaming reply's publishes
/// don't each redraw it. While the list scrolls it waits too, and draws
/// once when the scroll comes to rest: right after launch the connection,
/// catalog, projects and live statuses publish many times a second, and a
/// redraw of the whole list on each cost the scroll its frames. Shown
/// again by a chat popping off it (not by a tab switch, where nothing
/// slides), the list draws what it missed once the pop has slid: drawn as the finger lifted, the whole list's bodies held
/// the slide's first frame 158 to 175 ms (an iPhone 16 Pro Max,
/// 2026-11-14), and the rows it shows meanwhile are the ones it showed as
/// the chat opened.
/// What shows a list the shell keeps under pushed screens (the Chats list,
/// a project's page): its tab, and nothing pushed over it.
struct V2ListVisibility: Equatable {
    var tabActive: Bool
    var covered: Bool
    /// The list beside the chat (a wide window, the list not hidden): a
    /// change uncovers or covers it without a slide.
    var split: Bool
    var isShown: Bool { tabActive && !covered }

    init(tabActive: Bool, covered: Bool, split: Bool) {
        self.tabActive = tabActive
        self.covered = covered
        self.split = split
    }

    /// A tab's root list or page as the shell's context has it: covered
    /// while a chat or a page is pushed over the root.
    init(shell: V2ShellContext) {
        self.init(tabActive: shell.isTabActive, covered: shell.isRootCovered, split: shell.isSplit)
    }

    /// Uncovered by a pop on the shown tab: the chat slides off it. A tab
    /// switch (a pop landing on another tab included), or the window
    /// widening or the list's toggle putting it beside the chat, shows it
    /// with nothing sliding.
    func isPop(from was: V2ListVisibility) -> Bool {
        was.covered && !covered && was.tabActive && tabActive && was.split == split
    }
}

/// The tab's held updates, for a shared leaf (a bot's face) that also
/// draws outside a tab: inside one it follows the tab's updates, outside it
/// AppState itself (`BotMonogramView`).
private struct V2ShownUpdatesKey: EnvironmentKey {
    static let defaultValue: V2ShownUpdates? = nil
}

extension EnvironmentValues {
    var v2ShownUpdates: V2ShownUpdates? {
        get { self[V2ShownUpdatesKey.self] }
        set { self[V2ShownUpdatesKey.self] = newValue }
    }
}

@MainActor
final class V2ShownUpdates: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    /// Set by the list from the shell's context.
    var isShown = true {
        didSet {
            // Covered, it isn't scrolling: what the scroll held waits for
            // the list to show again.
            if !isShown {
                endScrolling()
                // Covered again before it drew: the next showing draws.
                revealTask?.cancel()
                revealTask = nil
                revealEnd = nil
                burstUntil = nil
                // A burst's draw still waiting goes with it, so shown again
                // the list draws at once, not when that wait runs out.
                if drawScheduled {
                    drawTask?.cancel()
                    drawTask = nil
                    drawScheduled = false
                    missedUpdate = true
                }
            }
            guard isShown, !oldValue else { return }
            // Shown by a pop, it waits out the slide even with nothing
            // missed, so a publish during the slide waits too.
            if revealDelay > 0 {
                reveal()
            } else {
                if missedUpdate {
                    missedUpdate = false
                    draw()
                }
                resumeSettledWaiters()
            }
        }
    }
    /// Whether a publish is waiting for the list to show.
    var heldAnUpdate: Bool { missedUpdate || drawScheduled }
    /// How long a list shown again waits at most to draw what it missed:
    /// the list sets `popSlide` when a pop shows it, zero (at once)
    /// otherwise. A pop's wait ends sooner, as the screen popped off it
    /// goes (`routeLeft`).
    var revealDelay: TimeInterval = 0
    /// The longest a pop's wait lasts. A pop's slide runs 0.45 s, a Bot
    /// Chat's zoom back into its portrait 0.9 to 1.2 s (a device trace,
    /// 2026-11-24); the wait ends with whichever as its screen goes.
    static let popSlide: TimeInterval = 1.5
    private var revealTask: Task<Void, Never>?
    private var revealEnd: AnyCancellable?
    /// A screen pushed on a tab (a chat, a page) left the screen: posted by
    /// the shell's routes as they disappear.
    static let routeLeft = Notification.Name("conduit.v2RouteLeft")
    /// After a pop's wait, what's published for this long (the reads it
    /// held, answering one by one) draws once, at its end.
    var popBurst: TimeInterval = 0.5
    private var burstUntil: Date?

    /// The list's visibility changed: shown by a pop it waits out the
    /// slide; by a tab switch or a split change, nothing slides, so it
    /// draws at once.
    func follow(_ now: V2ListVisibility, from was: V2ListVisibility) {
        revealDelay = now.isPop(from: was) ? Self.popSlide : 0
        // A split change during a pop's wait: nothing slides any more, so
        // what it missed draws now.
        if was.isShown, now.isShown, revealDelay == 0, revealTask != nil {
            revealTask?.cancel()
            revealTask = nil
            revealEnd = nil
            if missedUpdate {
                missedUpdate = false
                passOn()
            }
            resumeSettledWaiters()
        }
        isShown = now.isShown
    }

    private func reveal() {
        let delay = revealDelay
        // The screen popped off it is gone: the slide or zoom is over. A
        // turn later, outside the disappearance's own callback.
        revealEnd = NotificationCenter.default.publisher(for: Self.routeLeft)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.endReveal() }
            }
        revealTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            endReveal()
        }
    }

    private func endReveal() {
        guard revealTask != nil else { return }
        revealTask?.cancel()
        revealTask = nil
        revealEnd = nil
        if missedUpdate {
            missedUpdate = false
            passOn()
        }
        burstUntil = now().addingTimeInterval(popBurst)
        resumeSettledWaiters()
    }

    /// Within the burst after a pop's wait.
    private var inBurst: Bool {
        guard let burstUntil else { return false }
        if now() < burstUntil { return true }
        self.burstUntil = nil
        return false
    }

    // MARK: Reads after a pop

    /// Shown, and past a pop's slide.
    var hasSettled: Bool { isShown && revealTask == nil }
    private var settledWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Returns once the list is shown and a pop's slide is over: the reads
    /// it starts as it shows again (the roster, each bot's work, its rooms)
    /// wait for this, so their work and publishes don't hold the slide's
    /// main thread (a device trace, 2026-11-24: 150 to 300 ms at each pop).
    /// Everything asked meanwhile runs together once it's over. A task
    /// cancelled while it waits (the list covered again and gone) returns
    /// at once; its caller checks `Task.isCancelled`.
    func settled() async {
        // Asked again after each wait: the list can be covered again
        // between a waiter's release and its turn to run.
        while !hasSettled, !Task.isCancelled {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if hasSettled || Task.isCancelled {
                        continuation.resume()
                    } else {
                        settledWaiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.settledWaiters.removeValue(forKey: id)?.resume() }
            }
        }
    }

    deinit {
        for waiter in settledWaiters.values { waiter.resume() }
    }

    private func resumeSettledWaiters() {
        guard hasSettled, !settledWaiters.isEmpty else { return }
        let waiters = settledWaiters
        settledWaiters = [:]
        for waiter in waiters.values { waiter.resume() }
    }
    /// Set by the list: a chat is open beside it.
    var coalesces = false
    /// Whether a list it draws is scrolling (a drag, a fling, or a scroll
    /// the app runs). Each list reports its own scroll, so one list's
    /// teardown during the Sessions/Projects slide doesn't end another's.
    var isScrolling: Bool { !scrollingLists.isEmpty }
    private var scrollingLists: Set<AnyHashable> = []

    /// A list's scroll moved on a phase or came to rest. Each new phase
    /// (a drag, then the fling after it) restarts the hold.
    func setScrolling(_ scrolling: Bool, by list: AnyHashable) {
        if scrolling {
            scrollingLists.insert(list)
            scrollStartedAt = now()
        } else if scrollingLists.remove(list) != nil, scrollingLists.isEmpty {
            scrollEnded()
        }
    }

    /// Every scroll ends: the list is covered, or the app left the screen,
    /// where a scroll view may never report coming to rest.
    func endScrolling() {
        guard isScrolling else { return }
        scrollingLists.removeAll()
        scrollEnded()
    }

    private func scrollEnded() {
        // The next scroll's hold gets a timer of its own.
        holdLimitTask?.cancel()
        holdLimitTask = nil
        guard missedScrollUpdate else { return }
        missedScrollUpdate = false
        passOn()
    }
    /// A scroll that never rests (a slow drag held on screen) draws what it
    /// held back after this long, so the list doesn't stay stale.
    var scrollHoldLimit: TimeInterval = 2
    private var scrollStartedAt = Date.distantPast
    private var missedScrollUpdate = false
    private var holdLimitTask: Task<Void, Never>?
    /// The clock the hold reads; tests set their own.
    var now: () -> Date = Date.init
    /// How long the list beside a chat waits to draw the publishes since.
    var coalescingDelay: TimeInterval = 0.5
    private var missedUpdate = false
    private var drawScheduled = false
    private var drawTask: Task<Void, Never>?
    private var subscription: AnyCancellable?
    private var defaultsSubscription: AnyCancellable?
    /// The list's saved settings, read through here rather than
    /// `@AppStorage`: SwiftUI redraws every `@AppStorage` view on any write
    /// to the defaults, whatever its key, and a chat saves its scroll
    /// position there.
    let defaults: UserDefaults
    private let defaultsKeys: [String]
    private var defaultsValues: [NSObject?]

    /// Read through here by the list's rows, which follow these updates.
    /// Held strongly: AppState never holds the gate, and the sink below
    /// holds the gate weakly.
    let appState: AppState

    init(_ appState: AppState, defaults: UserDefaults = .standard, defaultsKeys: [String] = []) {
        self.appState = appState
        self.defaults = defaults
        self.defaultsKeys = defaultsKeys
        defaultsValues = Self.values(of: defaultsKeys, in: defaults)
        subscription = appState.objectWillChange.sink { [weak self] _ in
            self?.passOn()
        }
        guard !defaultsKeys.isEmpty else { return }
        defaultsSubscription = NotificationCenter.default
            .publisher(for: UserDefaults.didChangeNotification)
            .sink { [weak self] _ in
                // A write from elsewhere; the list's own go through `set`.
                Task { @MainActor [weak self] in self?.defaultsChanged() }
            }
    }

    /// Settings shared by held tabs and live sheets or panels.
    static let compactPagesKey = "conduit.livePages.list"
    static let pageDefaultsKeys = [ArtifactsClient.showMissingKey, compactPagesKey]

    var compactPages: Bool {
        get { defaults.bool(forKey: Self.compactPagesKey) }
        set { set(newValue, forKey: Self.compactPagesKey) }
    }

    /// Saves one of the list's settings and redraws it at once, shown, or
    /// once it shows: a key it doesn't watch too, so a host that left a
    /// key out still draws its own write.
    func set(_ value: Any?, forKey key: String) {
        defaults.set(value, forKey: key)
        defaultsValues = Self.values(of: defaultsKeys, in: defaults)
        if isShown { draw() } else { missedUpdate = true }
    }

    private func passOn() {
        // Covered, or shown again and still sliding in: it waits.
        guard isShown, revealTask == nil else { missedUpdate = true; return }
        guard !holdsForScroll() else { holdForScroll(); return }
        let burst = inBurst
        guard coalesces || burst else { draw(); return }
        guard !drawScheduled else { return }
        drawScheduled = true
        let delay = coalesces ? coalescingDelay : max(0, burstUntil?.timeIntervalSince(now()) ?? 0)
        drawTask = Task { @MainActor [weak self] in
            // Cancelled only when covered, which has already taken it off.
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            drawScheduled = false
            drawTask = nil
            // Covered meanwhile, it waits for the list to show again (and
            // shown again, for the slide in); scrolling, for the scroll to
            // rest.
            if !isShown || revealTask != nil {
                missedUpdate = true
            } else if holdsForScroll() {
                holdForScroll()
            } else {
                draw()
            }
        }
    }

    /// Scrolling, and the hold since the scroll started (or since the last
    /// draw during it) hasn't run out.
    private func holdsForScroll() -> Bool {
        isScrolling && now().timeIntervalSince(scrollStartedAt) < scrollHoldLimit
    }

    /// Holds a publish until the scroll rests, or until the hold runs out
    /// even if nothing else publishes meanwhile.
    private func holdForScroll() {
        missedScrollUpdate = true
        guard holdLimitTask == nil else { return }
        let wait = max(scrollHoldLimit - now().timeIntervalSince(scrollStartedAt), 0.05)
        holdLimitTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            guard let self else { return }
            holdLimitTask = nil
            // A draw meanwhile restarted the hold; passing on holds again.
            if missedScrollUpdate { passOn() }
        }
    }

    /// A draw during a scroll restarts its hold.
    private func draw() {
        if isScrolling { scrollStartedAt = now() }
        missedScrollUpdate = false
        objectWillChange.send()
    }

    /// A write from elsewhere to a key the list watches.
    private func defaultsChanged() {
        let values = Self.values(of: defaultsKeys, in: defaults)
        guard values != defaultsValues else { return }
        defaultsValues = values
        passOn()
    }

    /// Property-list values, compared by `isEqual:`.
    private static func values(of keys: [String], in defaults: UserDefaults) -> [NSObject?] {
        keys.map { defaults.object(forKey: $0) as? NSObject }
    }
}

/// A page a tab shows (Pulse, Artifacts), holding AppState's changes back
/// while it isn't on screen: another tab selected over it, or a chat pushed
/// over it. Shown again, it draws once with what it missed, after a pop's
/// slide (audit 1722). Beside a chat, a streamed reply's bursts draw once,
/// as the Chats list's do. `root`: the tab's root (or the split list's),
/// which the shell's path says is covered; otherwise a pushed route.
struct V2HeldPage<Page: View>: View {
    @StateObject private var updates: V2ShownUpdates
    @Environment(\.v2Shell) private var shell
    private let root: Bool
    private let page: Page
    @State private var mounted = false
    /// A pushed route gone once already: the next appearance is a chat
    /// popping off it.
    @State private var wasCovered = false

    init(appState: AppState, root: Bool, @ViewBuilder page: () -> Page) {
        self.root = root
        self.page = page()
        _updates = StateObject(wrappedValue: Self.makeUpdates(appState, root: root))
    }

    var body: some View {
        page
            .environmentObject(updates)
            // The root follows the shell's path, as the Chats list: born
            // under a restored chat it starts held, and that chat's pop
            // waits out the slide.
            .onChange(of: Self.visibility(in: shell), initial: true) { was, now in
                guard root else { return }
                updates.follow(now, from: was)
            }
            // A pushed route follows its own appearance: the shell's path
            // can't say what sits above it.
            .onAppear {
                mounted = true
                guard !root else { return }
                // Restored under a chat at launch, it has never gone, but
                // it held what was published since it was made: that
                // chat's pop slides too.
                updates.revealDelay = Self.revealDelay(uncoveredByPop: wasCovered || updates.heldAnUpdate)
                updates.isShown = Self.isShown(mounted: true, in: shell)
            }
            .onDisappear {
                mounted = false
                guard !root else { return }
                wasCovered = true
                updates.isShown = false
            }
            .onChange(of: shell.isTabActive) { _, _ in
                guard !root else { return }
                // A tab switch slides nothing: it draws at once.
                updates.revealDelay = 0
                updates.isShown = Self.isShown(mounted: mounted, in: shell)
            }
            .onChange(of: shell.hasChatBeside, initial: true) { _, beside in
                updates.coalesces = beside
            }
    }

    /// A pushed route starts held until it appears: one restored under a
    /// chat never draws until that chat pops.
    static func makeUpdates(_ appState: AppState, root: Bool) -> V2ShownUpdates {
        let updates = V2ShownUpdates(appState, defaultsKeys: V2ShownUpdates.pageDefaultsKeys)
        if !root { updates.isShown = false }
        return updates
    }

    static func visibility(in shell: V2ShellContext) -> V2ListVisibility {
        V2ListVisibility(shell: shell)
    }

    /// A pushed route on screen: mounted and not under a chat pushed over
    /// it (its `onDisappear`), in the tab that shows.
    static func isShown(mounted: Bool, in shell: V2ShellContext) -> Bool {
        mounted && shell.isTabActive
    }

    static func revealDelay(uncoveredByPop: Bool) -> TimeInterval {
        uncoveredByPop ? V2ShownUpdates.popSlide : 0
    }
}

/// AppState's publishes passed straight on, for a view that reads through
/// held updates (the Artifacts list, the Folder tab) where nothing holds
/// them: a chat's sheet or panel, a bot's overview.
struct V2LiveUpdates<Content: View>: View {
    @StateObject private var updates: V2ShownUpdates
    private let content: Content

    init(appState: AppState, @ViewBuilder content: () -> Content) {
        self.content = content()
        _updates = StateObject(wrappedValue: Self.makeUpdates(appState))
    }

    var body: some View {
        content.environmentObject(updates)
    }

    /// Shown, drawing each publish at once: nothing coalesces or waits.
    static func makeUpdates(_ appState: AppState) -> V2ShownUpdates {
        V2ShownUpdates(appState, defaultsKeys: V2ShownUpdates.pageDefaultsKeys)
    }
}

extension View {
    /// Tells `updates` while this scroll view moves, so a burst of publishes
    /// waits for it to rest (iOS 18's scroll phases).
    func v2HoldsUpdatesWhileScrolling(_ updates: V2ShownUpdates) -> some View {
        modifier(V2ScrollHold(updates: updates))
    }
}

private struct V2ScrollHold: ViewModifier {
    let updates: V2ShownUpdates
    /// This list, among the ones `updates` draws.
    @State private var id = UUID()
    /// VoiceOver reads the rows as they scroll by, so they stay current.
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in
                updates.setScrolling(phase != .idle && !voiceOver, by: id)
            }
            .onDisappear { updates.setScrolling(false, by: id) }
    }
}

struct V2Shell: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    /// The bar's order and the tabs it shows (Settings > Appearance > Tabs).
    @ObservedObject private var tabLayout = V2TabLayoutStore.shared
    /// Per-dashboard pinned bot selection for `V2Tab.pinnedBot`.
    @ObservedObject private var pinnedBotStore = PinnedBotStore.shared
    @State private var selectedTab: V2Tab
    /// Composer expansion / typing state emitted by `V2Tab.pinnedBot`'s root
    /// `V2ConversationScreen`, used to hide the floating tab bar while typing.
    @State private var pinnedComposerExpanded = false
    @State private var pinnedComposerTyping = false
    /// The app opens on the first tab (Bots, until the user reorders them),
    /// or on the chat iOS closed it on (`V2ReopenedConversation`). Nothing
    /// is pushed during the launch's first layout: a push then, even
    /// without animation, left the app never idle, so a reopened chat is
    /// in the path from the start.
    @State private var chatsPath: [V2Route] = []
    @State private var botsPath: [V2Route] = []
    /// Pulse, Artifacts, and Inbox as tabs: only a chat opened from the page is
    /// ever pushed over it.
    @State private var pulsePath: [V2Route] = []
    @State private var artifactsPath: [V2Route] = []
    @State private var inboxPath: [V2Route] = []
    /// Places: its pages (Pulse, Artifacts, Inbox, Live Pages) pushed over
    /// it, and a chat opened from one of them.
    @State private var placesPath: [V2Route] = []
    /// Bots Home's portraits and the Bot Chats they open (BotZoomSource).
    @Namespace private var botZoom
    /// The custom bar keeps a tab alive once it has been opened, so its
    /// scroll position and pushed screens survive switching away.
    @State private var visitedTabs: Set<V2Tab>
    @State private var contentFaded = false
    @State private var contentShift: CGFloat = 0
    @State private var profileSwitchToken = 0
    /// A profile tapped while a switch runs, switched to once it ends.
    @State private var queuedProfilePick = V2QueuedProfilePick()
    /// A strip pick made during a call, waiting on the user's answer (issue 2390).
    @State private var pendingCallEndingSwitch: CallEndingSwitch?
    /// A switch picked from the strip is running, from the first tap's
    /// fade-out until the switch is over.
    @State private var isPickingProfile = false
    /// A strip pick is still fading out and hasn't started its switch: a
    /// switch started elsewhere meanwhile doesn't bring the content back.
    @State private var isFadingOutForPick = false
    /// A tab the shell switched to itself, which skips the selection click.
    @State private var programmaticTab: V2Tab?
    /// A settings link waiting for the Settings tab to open its page.
    @State private var settingsLink: ConduitAppLink.SettingsLink?
    /// The window's record of the chat showing, for the launch after iOS
    /// ends Conduit in the background (MainView's SceneStorage).
    @Binding private var conversationOnLeave: String
    /// A launch whose group room opens again once Hermes is connected.
    @State private var roomToReopen: V2ReopenedConversation.Launch?
    /// The floating bar's height as last laid out (the capsule and the
    /// voice button, with their bottom padding).
    @State private var tabBarHeight: CGFloat = 62
    /// An iPhone Duo's side status strip, where the tabs stand instead of
    /// floating over the screens' bottom (`V2StatusStrip`).
    @State private var statusStrip: V2StatusStrip?
    /// The room a screen keeps under the floating bar: none while the tabs
    /// stand in the status strip.
    private var barClearance: CGFloat { statusStrip == nil ? tabBarHeight : 0 }
    @AppStorage(V2MainButtonPreference.key) private var mainButtonNewChat = V2MainButtonPreference.defaultValue
    @AppStorage(V2ChatListPreference.key) private var chatListBeside = V2ChatListPreference.defaultValue
    /// The open chat's Work or Artifacts panel wants a half of a Duo half
    /// open as a book, the list's (`V2ChatPanelWantsFoldHalfKey`).
    @State private var chatPanelWantsFoldHalf = false
    @AppStorage(V2SplitLayout.listWidths.key) private var storedListWidth = Double(V2SplitLayout.listWidths.standard)
    /// The list's width while its line is dragged (`ColumnDivider`).
    @State private var draggedListWidth: CGFloat?
    /// The window's width the tabs last laid out by: an iPhone turned
    /// sideways for a bot's screen in full screen keeps it
    /// (`InterfaceOrientationGate.layoutWidth`).
    @State private var layoutWidth: CGFloat?

    /// - Parameters:
    ///   - conversationOnLeave: the window's record of the chat showing,
    ///     kept current here.
    ///   - reopening: where this launch opens, from that record
    ///     (`V2ReopenedConversation.launch`); nil opens on the first tab.
    ///   - showsPulse: whether this dashboard has Pulse, so a first tab of
    ///     Pulse passes the launch to the next one where it doesn't.
    ///   - inboxAvailability: the Inbox's capability on this dashboard.
    ///     `.unknown` (a cold launch that hasn't asked yet) keeps an Inbox
    ///     launch intent; only `.unsupported` takes the tab away.
    init(conversationOnLeave: Binding<String> = .constant(""), reopening launch: V2ReopenedConversation.Launch? = nil, showsPulse: Bool = true, inboxAvailability: HermesInboxState.Availability = .unsupported) {
        _conversationOnLeave = conversationOnLeave
        _roomToReopen = State(initialValue: launch?.roomID == nil ? nil : launch)
        let layout = V2TabLayoutStore.shared.layout
        let showsInbox = inboxAvailability != .unsupported
        var unavailableAtLaunch: Set<V2Tab> = []
        if !showsPulse { unavailableAtLaunch.insert(.pulse) }
        if !showsInbox { unavailableAtLaunch.insert(.inbox) }
        var opensOn = layout.first(without: unavailableAtLaunch)
        switch launch?.tab {
        case .bots?:
            opensOn = .bots
            _botsPath = State(initialValue: launch?.path ?? [])
        case .chats?:
            opensOn = .chats
            _chatsPath = State(initialValue: launch?.path ?? [])
        case .pulse?:
            opensOn = .pulse
            _pulsePath = State(initialValue: launch?.path ?? [])
        case .artifacts?:
            opensOn = .artifacts
            _artifactsPath = State(initialValue: launch?.path ?? [])
        case .inbox?:
            if showsInbox {
                opensOn = .inbox
                _inboxPath = State(initialValue: launch?.path ?? [])
            }
        case .places?:
            opensOn = .places
            _placesPath = State(initialValue: launch?.path ?? [])
        case .tasks?, .settings?, .pages?, .studio?, .code?, .pinnedBot?, nil:
            break
        }
        _selectedTab = State(initialValue: opensOn)
        _visitedTabs = State(initialValue: layout.madeAtLaunch(opensOn: opensOn))
    }

    /// Whether the visible tab shows the conversation.
    /// The chat's screen left every tab (not moved from one to another):
    /// a Bot Chat still on its way stands down.
    private func standDownIfChatLeft() {
        guard !conversationPushed else { return }
        ResponsivenessSignposts.signposter.emitEvent("Chat popped")
        appState.noteChatScreenLeft()
        appState.standDownBotChatOnItsWay()
        // A link's or a push's open still on its way too, so it can't push
        // the chat left on screen back over the list (issue 4354).
        appState.standDownChatOpenOnItsWay()
        // And a tapped notification's chat shown before its route ran.
        appState.standDownNotificationChatShownEarly()
    }

    private var conversationVisible: Bool {
        path(of: selectedTab).last == .conversation
    }

    /// Whether `V2Tab.pinnedBot` currently resolves to a live bot (showing its
    /// root `V2ConversationScreen`, not the deleted/loading empty state).
    private var pinnedBotShowsChat: Bool {
        if case .bot = appState.resolvedPinnedBot(store: pinnedBotStore) {
            return true
        }
        return false
    }

    /// Whether the pinned bot tab's composer is expanded or actively typing.
    private var pinnedComposerActive: Bool {
        pinnedComposerExpanded || pinnedComposerTyping
    }

    /// Whether the visible tab is showing a conversation screen (either a pushed
    /// `.conversation` route or `.pinnedBot`'s root Bot Chat).
    private var conversationShowingOnScreen: Bool {
        conversationVisible || (selectedTab == .pinnedBot && pinnedBotShowsChat)
    }

    /// Whether the visible tab shows the Pulse screen, which takes the
    /// whole window as a chat does: no tabs or voice button. Split, it is a
    /// page in the list column, over the bar like Artifacts.
    private var pulseVisible: Bool {
        selectedTab != .pulse && path(of: selectedTab).last == .pulse
    }

    /// What the window keeps for a launch after iOS ends Conduit: where
    /// the showing chat or room is.
    private var conversationToReopen: V2ReopenedConversation? {
        V2ReopenedConversation.kept(
            showing: conversationVisible ? selectedTab : nil,
            path: path(of: selectedTab),
            roomID: appState.activeRoomSurface?.room.roomID
        )
    }

    /// The room a launch reopens, once Hermes is connected and only while
    /// the tab is still as the launch left it (no tap took the reader
    /// elsewhere meanwhile).
    @MainActor private func reopenRoomIfWaiting() async {
        guard appState.isConnected, roomToReopen?.roomID != nil else { return }
        // A notification, widget or Shortcut at launch pushes its own chat:
        // opening the room would cancel it, so the room gives way.
        if appState.hasPendingExplicitNavigation {
            roomToReopen = nil
            conversationOnLeave = conversationToReopen?.encoded ?? ""
            return
        }
        func step() -> V2ReopenedConversation.RoomStep {
            // Read the launch again each time: a capability answer can move
            // it to another tab while a list read is out, and the moved
            // launch must not be judged by the tab it left.
            guard let launch = roomToReopen else { return .giveUp }
            return launch.roomStep(
                in: appState.shownGroupRooms,
                // Only Hermes' whole list proves a room is gone; a partial
                // page leaves it waiting.
                listed: (appState.groupRoomsListed && appState.groupRoomsComplete)
                    || appState.groupChatPhase == .gatewayUnsupported,
                tab: selectedTab,
                path: path(of: launch.tab),
                roomOpen: appState.activeRoomSurface != nil
            )
        }
        func hermesListed() -> Bool {
            appState.groupRoomsListed || appState.groupChatPhase == .gatewayUnsupported
        }
        var next = step()
        // A room found only in the kept list waits for Hermes' own list, so
        // the open doesn't refresh it and show an error nobody tapped for.
        if next == .askHermes || (next != .giveUp && !hermesListed()) {
            await appState.refreshGroupChatSupport()
            // Cut short (the connection dropped) or still unlisted: kept for
            // the next connection. Given up meanwhile: nothing to open.
            guard roomToReopen != nil else { return }
            guard !Task.isCancelled, appState.isConnected, hermesListed() else { return }
            next = step()
        }
        switch next {
        case .askHermes:
            // Hermes hasn't listed its rooms yet: kept for the next connection.
            return
        case .giveUp:
            roomToReopen = nil
            conversationOnLeave = conversationToReopen?.encoded ?? ""
        case .open(let room):
            // A destination that came in while Hermes listed its rooms wins.
            guard !appState.hasPendingExplicitNavigation else {
                roomToReopen = nil
                conversationOnLeave = conversationToReopen?.encoded ?? ""
                return
            }
            await appState.openGroupRoom(room)
            // Opened: its screen keeps the record from here. A failed or cut
            // short open stays kept, and tries again on the next connection.
            if appState.activeRoomSurface?.room.roomID == room.roomID {
                roomToReopen = nil
            } else if !Task.isCancelled, step() == .giveUp {
                // The open read Hermes' list, and the room is gone from it.
                roomToReopen = nil
                conversationOnLeave = conversationToReopen?.encoded ?? ""
            }
        }
    }

    /// Gives up a waiting room once the reader left the launch's screen (a
    /// tab, a page, a chat), and keeps what's showing instead.
    private func giveUpRoomIfLeft() {
        guard let launch = roomToReopen, !launch.isUntouched(
            tab: selectedTab,
            path: path(of: launch.tab),
            roomOpen: appState.activeRoomSurface != nil
        ) else { return }
        roomToReopen = nil
        conversationOnLeave = conversationToReopen?.encoded ?? ""
    }

    /// Whether any tab holds the conversation, shown or not.
    private var conversationPushed: Bool {
        V2Tab.chatTabs.contains { path(of: $0).contains(.conversation) }
    }

    /// Whether a screen is pushed over the tab's root. Split, the chat
    /// sits beside the list rather than over it.
    private func isRootCovered(_ tab: V2Tab, split: Bool) -> Bool {
        let path = path(of: tab)
        return split ? path.contains { $0 != .conversation } : !path.isEmpty
    }

    private func path(of tab: V2Tab) -> [V2Route] {
        switch tab {
        case .chats: chatsPath
        case .bots: botsPath
        case .pulse: pulsePath
        case .artifacts: artifactsPath
        case .inbox: inboxPath
        case .places: placesPath
        case .tasks, .settings, .pages, .studio, .code, .pinnedBot: []
        }
    }

    /// Changes a tab's path where it has one.
    private func changePath(of tab: V2Tab, _ change: (inout [V2Route]) -> Void) {
        switch tab {
        case .chats: change(&chatsPath)
        case .bots: change(&botsPath)
        case .pulse: change(&pulsePath)
        case .artifacts: change(&artifactsPath)
        case .inbox: change(&inboxPath)
        case .places: change(&placesPath)
        case .tasks, .settings, .pages, .studio, .code, .pinnedBot: break
        }
    }

    /// What the voice button starts: on a project's page, a chat in its
    /// folder; anywhere else in the tabs, a new call. The list's own top
    /// screen decides, so a chat open beside a project's page keeps it.
    private var voiceContext: V2VoiceContext {
        if selectedTab == .chats, case .project(let project)? = V2SplitLayout.listRoutes(chatsPath).last {
            return .project(project)
        }
        // Bots Home itself, not Pulse or Artifacts over it: a call to one
        // of the bots.
        if selectedTab == .bots, V2SplitLayout.listRoutes(botsPath).isEmpty {
            return .bots
        }
        return .home
    }

    /// The tabs, one column or split by the window's width, which the
    /// reader already has at the first layout: a wide iPad opens split
    /// rather than laying the tabs out once as a phone's. The width stays
    /// live, so a window resized across the threshold (Stage Manager, Split
    /// View) switches layout and rebuilds the tab's stacks: the paths, and
    /// so the open chat, carry over; the tab's own state (the list's scroll
    /// position, its search) doesn't. Hiding the list (the chat's toggle,
    /// Settings > Appearance) gives a wide window the phone's one column
    /// the same way. The list's column is as wide as the user dragged it
    /// (`V2SplitLayout.listWidths`), less on a window without the room.
    private var sizedTabs: some View {
        GeometryReader { proxy in
            // Turned sideways for a bot's screen in full screen, an iPhone
            // stays one column: splitting rebuilds the stacks, and the
            // screen's sheet closed with them.
            let width = InterfaceOrientationGate.layoutWidth(live: proxy.size.width, kept: layoutWidth)
            let canSplit = V2SplitLayout.isSplit(width: width)
            // Half open as a book, the columns meet at the crease, and a
            // hidden list shows again so no chat spans it (issue 3593).
            let fold = canSplit ? WindowFold.reading(proxy)?.sideBySideHalves(width: width) : nil
            let split = V2SplitLayout.isSplit(width: width, showsList: V2SplitLayout.showsList(userBeside: chatListBeside, fold: fold))
            let list = V2SplitLayout.ListColumn(window: width, stored: storedListWidth, dragged: draggedListWidth,
                                                fold: fold, setAside: fold != nil && chatPanelWantsFoldHalf)
            let strip = V2StatusStrip(insets: proxy.safeAreaInsets, isPhone: UIDevice.current.userInterfaceIdiom == .phone)
            tabs(split: split, canSplit: canSplit, list: list)
                // The bars and the screens' clearance under them read it
                // from here together, so they change in the same pass.
                .onChange(of: strip, initial: true) { _, strip in
                    if statusStrip != strip { statusStrip = strip }
                }
                .onChange(of: proxy.size.width, initial: true) { _, live in
                    layoutWidth = InterfaceOrientationGate.layoutWidth(live: live, kept: layoutWidth)
                }
                // Held: the window's width once the hold ends.
                .task(id: proxy.size.width) {
                    let live = proxy.size.width
                    guard let held = layoutWidth, held != live else { return }
                    await InterfaceOrientationGate.layoutReleased()
                    guard !Task.isCancelled else { return }
                    layoutWidth = InterfaceOrientationGate.layoutWidth(live: live, kept: layoutWidth)
                }
                // The window's side safe area as the shell has it, outside
                // every stack: each tab's screens take it, or their
                // column's share of it, in place of what UIKit hands their
                // stack, and never grow past the column's width
                // (`windowSideContent`, #1900).
                .environment(\.windowSideInsets, WindowSideInsets(proxy.safeAreaInsets, width: proxy.size.width))
                // Half open as a book with the list beside, a chat's panel
                // takes the list's half, which the chat asks for here.
                // The list steps aside and back with the panel's own ease,
                // not in one jump (issue 3771).
                .onPreferenceChange(V2ChatPanelWantsFoldHalfKey.self) { wants in
                    guard chatPanelWantsFoldHalf != wants else { return }
                    withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { chatPanelWantsFoldHalf = wants }
                }
                .environment(\.v2Shell, V2ShellContext(pickProfile: { pickProfile($0) }, pickProfileLeavingAll: { pickProfile($0, leavesAll: true) }, dropQueuedProfilePick: { queuedProfilePick = V2QueuedProfilePick() }, showScheduledRuns: showScheduledRuns, openOnlyProject: { project in
                    guard selectedTab == .chats, chatsPath.isEmpty else { return }
                    chatsPath.append(.project(project))
                }, values: .init(contentFaded: contentFaded, contentShift: contentShift, isSplit: split, canSplit: canSplit, listBesideByFold: fold != nil, foldHalves: list.isSetAside ? fold : nil, hasStatusStrip: strip != nil, statusStripIsTrailing: strip?.edge == .trailing, isPickingProfile: isPickingProfile)))
        }
    }

    var body: some View {
        sizedTabs
            .background { HermesInboxReader() }
            .callEndingSwitchConfirmation($pendingCallEndingSwitch)
            .onChange(of: conversationShowingOnScreen, initial: true) { _, visible in
                // A main window opened by a chat window's Open in Main
                // Window shows that chat, not the list.
                if !visible, appState.mainWindowOpensChat {
                    appState.mainWindowOpensChat = false
                    openConversation()
                    return
                }
                // Covered means streaming rows needn't redraw and the chat
                // doesn't count as seen (AppState.showSidebar).
                if appState.showSidebar == visible {
                    appState.showSidebar = !visible
                }
            }
            .onChange(of: conversationToReopen, initial: true) { _, kept in
                // A room still waiting to open keeps its record until it
                // opens or is given up, so a launch cut short tries again.
                guard kept != nil || roomToReopen == nil else { return }
                // A chat or room on screen meanwhile: the reader moved on.
                if kept != nil { roomToReopen = nil }
                let value = kept?.encoded ?? ""
                if conversationOnLeave != value { conversationOnLeave = value }
            }
            // Again once Hermes lists its rooms, whichever screen asked.
            .task(id: [appState.isConnected, appState.groupRoomsListed]) { await reopenRoomIfWaiting() }
            // A page tapped while a room waits takes the reader elsewhere too.
            .onChange(of: chatsPath) { old, new in
                giveUpRoomIfLeft()
                if old.contains(.conversation) { standDownIfChatLeft() }
            }
            // Back from a chat's screen while a Bot Chat is on its way (the
            // edge swipe, Close beside the list): that open stands down
            // rather than land behind the list.
            .onChange(of: botsPath) { old, new in
                giveUpRoomIfLeft()
                if old.contains(.conversation) { standDownIfChatLeft() }
            }
            // And from Places, where Pulse, Artifacts and Inbox open when they aren't tabs.
            .onChange(of: placesPath) { old, new in
                giveUpRoomIfLeft()
                if old.contains(.conversation) { standDownIfChatLeft() }
            }
            // The same for a chat opened from Pulse, Artifacts, or Inbox as a tab.
            .onChange(of: [pulsePath, artifactsPath, inboxPath]) { old, new in
                giveUpRoomIfLeft()
                if old.contains(where: { $0.contains(.conversation) }) { standDownIfChatLeft() }
                // Back from a chat that kept Pulse's or Inbox's tab standing after the
                // dashboard stopped serving it: its page has nothing to
                // show, so the reader lands on the first tab left.
                if !appState.showsPulseScreen { leavePulseTabIfEmpty() }
                if appState.inboxScreenAvailability == .unsupported { leaveInboxTabIfEmpty() }
            }
            .onChange(of: appState.isModalSheetPresented) { _, presented in
                // A sheet's dismissal shows the chat again: what came in under
                // it is read now (#1579).
                if !presented { appState.clearShownChatNotifications() }
            }
            .onChange(of: appState.showSidebar) { _, covered in
                if !covered, !conversationShowingOnScreen {
                    // A call's screen covers the chat on its own; the list
                    // stays where it was behind it.
                    if appState.isVoiceCallScreenPresented {
                        appState.showSidebar = true
                    } else {
                        openConversation()
                    }
                } else if covered, conversationVisible {
                    closeConversation()
                }
            }
            .onChange(of: appState.isStartingNewChat || appState.showsPendingNewChat) { _, starting in
                // Tapping New Chat (e.g. V2NewChatButton when mainButtonNewChat
                // is enabled) while on Pinned Bot opens the ordinary new chat in Chats.
                if starting, selectedTab == .pinnedBot {
                    openConversation(ordinary: true)
                }
            }
            .onChange(of: pinnedBotStore.selections) { _, _ in
                appState.refreshTabMarks()
            }
            // The room's screen was popped (Back, the edge swipe, or the
            // return-to-list setting): leave the room, so it stops polling
            // and opens again on its next tap. Moving the screen between
            // tabs keeps it pushed in one of them. Waits out the pop so the
            // outgoing screen doesn't redraw as a chat while it slides away.
            // A row tap in that wait reopens the same room id, which the
            // room id change below can't see: the epoch moved, so the room
            // stays and its screen is pushed again.
            .onChange(of: conversationPushed) { _, pushed in
                guard !pushed, appState.activeRoomSurface != nil else { return }
                let epoch = appState.groupRoomEpoch
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !conversationPushed, appState.activeRoomSurface != nil else { return }
                    if appState.groupRoomEpoch == epoch {
                        appState.closeGroupRoom()
                    } else if !appState.isVoiceCallScreenPresented {
                        openConversation()
                    }
                }
            }
            // Leaving a group room another way (disband, server change)
            // ends that screen.
            .onChange(of: appState.activeRoomSurface?.room.roomID) { old, new in
                // Leaving: whichever tab holds the room's screen, even one
                // that isn't showing, drops it so it doesn't come back. A
                // chat opening in the room's place (Group Info's Ask and Wrap
                // Up, a push or link tapped in the room) shows there instead,
                // in the tab it belongs in, rather than leave the list under
                // a chat nobody can see.
                if old != nil, new == nil {
                    let handoff = conversationVisible ? appState.roomHandedTo : AppState.RoomHandoff.none
                    var popped = false
                    for tab in V2Tab.chatTabs where path(of: tab).last == .conversation {
                        changePath(of: tab) { $0.removeLast() }
                        popped = true
                    }
                    if handoff != AppState.RoomHandoff.none, !appState.isVoiceCallScreenPresented {
                        // A new chat has no id yet, so the Bot Chat open
                        // before the room would still place it in Bots.
                        openConversation(ordinary: handoff == .newChat)
                    }
                    // Only a pop that leaves no chat pushed reaches
                    // standDownIfChatLeft, which takes a route's mark.
                    appState.settleRouteChatScreenClose(popped: popped && !conversationPushed)
                } else {
                    appState.settleRouteChatScreenClose(popped: false)
                    if new != nil, !conversationVisible, !appState.isVoiceCallScreenPresented {
                        // A room opened without a row tap (just created) shows.
                        openConversation()
                    }
                }
            }
            .onChange(of: selectedTab) { _, tab in
                // A marker for the device trace: the tap's frame, or the
                // screen that asked for the tab, so an Animation Hitches
                // track can be lined up with what the person saw.
                ResponsivenessSignposts.signposter.emitEvent("Tab selected", "\(tab.rawValue, privacy: .public)")
                visitedTabs.insert(tab)
                if tab != .pinnedBot {
                    pinnedComposerExpanded = false
                    pinnedComposerTyping = false
                }
                giveUpRoomIfLeft()
                // Only a tab the user picked clicks; a chat or link that
                // switches tabs for them doesn't.
                if programmaticTab == tab {
                    programmaticTab = nil
                } else {
                    Haptics.selection()
                }
            }
            .onChange(of: appState.activeProfile) { _, _ in
                // The new profile's chats show as soon as it's active (its
                // saved list, until the live one lands), not once the whole
                // switch is over. A tap kept for after this switch keeps the
                // content out instead, so it doesn't flicker in and out
                // between the two.
                guard queuedProfilePick.profile == nil, !isFadingOutForPick else { return }
                fadeContentBackIn()
            }
            .onChange(of: appState.isProfileSwitching) { _, switching in
                // A strip switch drains its own kept tap when it ends; this
                // is for a switch started elsewhere (the picker sheet,
                // CarPlay).
                guard !switching, !isPickingProfile else { return }
                let leavesAll = queuedProfilePick.leavesAll
                guard let next = queuedProfilePick.take(
                    landedOn: appState.activeProfile,
                    dashboardID: appState.activeDashboardID
                ) else {
                    // A strip pick that waited behind it came to nothing.
                    fadeContentBackIn()
                    return
                }
                // Its haptic came with the tap.
                pickProfile(next, haptic: false, leavesAll: leavesAll)
            }
            .onChange(of: appState.showsPulseScreen, initial: true) { was, shows in
                // The bar and the ⌘ keys leave Pulse's tab out where this
                // dashboard has none.
                tabLayout.setAvailable(.pulse, shows)
                // No Pulse here any more (another dashboard, an older plugin): no badge or marks.
                guard was, !shows else { return }
                appState.pulseUnseen = 0
                appState.pulseSources = [:]
                appState.pulseHomeChatID = nil
                // Its tab goes too: the reader lands on the first tab left,
                // unless a chat opened from it is showing.
                leavePulseTabIfEmpty()
            }
            .onChange(of: appState.notifierPlugin.mayServe(PagesClient.capability), initial: true) { _, serves in
                // Live Pages' tab leaves the bar and the ⌘ keys where the
                // plugin keeps none; until it has answered, it stays.
                tabLayout.setAvailable(.pages, serves)
                guard !serves, selectedTab == .pages else { return }
                let next = tabLayout.layout.first(without: tabLayout.unavailable.union([.pages]))
                visitedTabs.insert(next)
                selectTab(next)
            }
            .onChange(of: appState.notifierPlugin.mayServe("terminals"), initial: true) { _, serves in
                // Code's tab leaves the bar and the ⌘ keys where the plugin
                // offers no terminals; until it has answered, it stays.
                tabLayout.setAvailable(.code, serves)
                guard !serves, selectedTab == .code else { return }
                let next = tabLayout.layout.first(without: tabLayout.unavailable.union([.code]))
                visitedTabs.insert(next)
                selectTab(next)
            }
            .onChange(of: appState.notifierPlugin.mayServe(StudioFilmsClient.capability), initial: true) { _, serves in
                // Studio's tab, where the person put it in the bar, goes
                // where the host keeps no films; until it has answered, it stays.
                tabLayout.setAvailable(.studio, serves)
                guard !serves, selectedTab == .studio else { return }
                let next = tabLayout.layout.first(without: tabLayout.unavailable.union([.studio]))
                visitedTabs.insert(next)
                selectTab(next)
            }
            .onChange(of: appState.inboxScreenAvailability, initial: true) { _, availability in
                let shows = availability != .unsupported
                tabLayout.setAvailable(.inbox, shows)
                guard !shows else { return }
                // The server says there is no Inbox, whether the launch
                // already knew (`.unsupported`) or found out now (`.unknown`
                // until the first answer): a waiting room keeps its room and
                // path on a tab that still exists.
                movePendingInboxLaunchOffUnsupportedTab()
                leaveInboxTabIfEmpty()
            }
            .onChange(of: appState.pulseOpenRequest, initial: true) { _, request in
                // The page reads the card to show and clears the request. A
                // push tapped at launch can ask before the shell is up.
                guard request != nil else { return }
                guard !appState.isModalSheetPresented else {
                    appState.pulseOpenRequest = nil
                    return
                }
                if tabLayout.tabs.contains(.pulse) {
                    // Pulse is a tab: its own page, back from a chat opened
                    // from it.
                    if !pulsePath.isEmpty { pulsePath.removeAll() }
                    visitedTabs.insert(.pulse)
                    selectTab(.pulse)
                    return
                }
                if placesPath.last != .pulse {
                    // Pushed in Places, where Pulse opens from. One Pulse
                    // page: over a chat opened from it, it comes back to the top.
                    placesPath.removeAll { $0 == .pulse }
                    placesPath.append(.pulse)
                }
                visitedTabs.insert(.places)
                selectTab(.places)
            }
            .onChange(of: appState.settingsLinkRequest) { _, page in
                guard let page else { return }
                appState.settingsLinkRequest = nil
                guard !appState.isModalSheetPresented else { return }
                settingsLink = page
                visitedTabs.insert(.settings)
                selectTab(.settings)
            }
            // ⌘1 to ⌘5, in the bar's order, and ⌘, (KeyboardShortcuts.swift);
            // nothing is in front, which the command checked.
            .focusedSceneValue(\.codeTabSelected, selectedTab == .code)
            .onReceive(KeyboardCommands.tabRequests) { tab in
                visitedTabs.insert(tab)
                selectTab(tab)
            }
            .onChange(of: appState.kanbanTaskOpenRequest) { _, request in
                // Tasks › Board opens the task and clears the request.
                guard request != nil else { return }
                guard !appState.isModalSheetPresented else {
                    appState.kanbanTaskOpenRequest = nil
                    return
                }
                visitedTabs.insert(.tasks)
                selectTab(.tasks)
            }
            .modifier(TabMarksPoll(connection: "\(appState.isConnected)|\(appState.activeDashboardID?.uuidString ?? "")", selected: selectedTab))
            .onDisappear {
                // Sign-in replaces the shell; nothing covers the chat there.
                appState.showSidebar = false
                appState.chatShownBesideList = false
            }
    }

    /// The gold button beside the tabs: voice, or New chat when the user
    /// swapped them (Settings > Appearance). A minimised call still comes
    /// back through it either way. Voice steps aside for a chat open beside
    /// the list, whose own voice button (and its way back to a minimised
    /// call) sits by the composer: two gold buttons read as a duplicate.
    @ViewBuilder private func voiceButton(chatVoiceBeside: Bool) -> some View {
        if mainButtonNewChat, appState.minimisedLiveVoice == nil {
            V2NewChatButton(context: voiceContext, onChatsList: selectedTab == .chats)
        } else if !chatVoiceBeside {
            V2VoiceButton(context: voiceContext)
        }
    }

    /// Pulse's and Inbox's tabs wear a dot for what's new; while one isn't
    /// in the bar, Places, where it opens from, wears it instead.
    private func dottedTabs(bar: [V2Tab]) -> Set<V2Tab> {
        var dotted: Set<V2Tab> = []
        if appState.pulseUnseen > 0 { dotted.insert(bar.contains(.pulse) ? .pulse : .places) }
        if appState.inboxHasUnread { dotted.insert(bar.contains(.inbox) ? .inbox : .places) }
        return dotted
    }

    /// The tabs over a custom glass capsule, the gold voice button
    /// beside it, on every iOS version. iOS 26's own tab bar has no place
    /// for a separate circle: a search-role tab sat inside the bar as a
    /// second Voice item under the button.
    /// Split (a wide iPad window), the bar stays up under the list column,
    /// beside the open chat. Settings opens where the chat would be, the
    /// Chats list kept beside it (`V2SplitLayout.settingsBesideList`).
    /// A wide window's screens with no list column (Tasks, a list the user
    /// hid beside the chat) center their content, and the bar centers
    /// under it rather than sitting alone in the corner.
    /// Under a list the user widened, the bar keeps its own width, centered
    /// under the list's column.
    /// On an iPhone Duo the tabs stand in the side status strip instead,
    /// under the clock and wifi, the main button at their foot
    /// (`V2StatusStrip`, Eric 2026-11-07): the screens beside it keep
    /// their whole height, nothing floating over their last rows.
    private func tabs(split: Bool, canSplit: Bool, list: V2SplitLayout.ListColumn) -> some View {
        let strip = statusStrip
        let settingsBeside = V2SplitLayout.settingsBesideList(split: split)
        let underList = V2SplitLayout.tabBarUnderList(split: split, tab: selectedTab)
        let barTabs = tabLayout.layout.bar(selected: selectedTab, without: tabLayout.unavailable)
        let dotted = dottedTabs(bar: barTabs)
        // Every tab, hidden ones included: one that's been opened stays
        // made behind the others, as a shown one does.
        let showsFloatingBar = V2PinnedBotBarLayout.showsFloatingTabBar(
            hasStatusStrip: strip != nil,
            selectedTab: selectedTab,
            split: split,
            listSetAside: list.isSetAside,
            conversationVisible: conversationVisible,
            pulseVisible: pulseVisible,
            pinnedBotShowsChat: pinnedBotShowsChat,
            pinnedComposerActive: pinnedComposerActive
        )
        let barChatVoiceBeside = V2PinnedBotBarLayout.hasChatVoiceBeside(
            selectedTab: selectedTab,
            split: split,
            path: path(of: selectedTab),
            inRoom: appState.activeRoomSurface != nil,
            pinnedBotShowsChat: pinnedBotShowsChat,
            roundButtonBeside: ChatVoiceButtonAction.roundButtonBeside()
        )
        return ZStack {
            ForEach(V2TabLayout.allTabs) { tab in
                // The selected tab shows from the tap's own frame; it joins
                // the visited ones right after. Split, Settings shows in
                // the Chats tab's chat column instead of a tab of its own.
                if (visitedTabs.contains(tab) || selectedTab == tab || (settingsBeside && tab == .chats && selectedTab == .settings)),
                   !(settingsBeside && tab == .settings) {
                    let isSelected = selectedTab == tab || (settingsBeside && tab == .chats && selectedTab == .settings)
                    let rootCovered = isRootCovered(tab, split: split)
                    // Settings in the chat column covers the chat.
                    let chatShown = !(tab == .chats && selectedTab == .settings)
                    let chatBeside = split && chatShown && path(of: tab).contains(.conversation)
                    let chatVoiceBeside = chatShown && V2SplitLayout.hasChatVoiceBeside(split: split, path: path(of: tab), inRoom: appState.activeRoomSurface != nil)
                    tabRoot(tab, split: split, canSplit: canSplit, list: list)
                        // Split, the list marks what shows beside it.
                        .environment(\.v2OpenBeside, split ? V2SplitLayout.openBeside(chatBeside: chatBeside, roomID: appState.activeRoomSurface?.room.roomID) : nil)
                        .transformEnvironment(\.v2Shell) {
                            $0.isTabActive = isSelected
                            $0.isRootCovered = rootCovered
                            $0.hasChatBeside = chatBeside
                            $0.showsChatRows = V2SplitLayout.showsChatRows(split: split, path: path(of: tab))
                            $0.hasChatVoiceBeside = chatVoiceBeside
                            $0.isChatCovered = !chatShown
                            // A hidden tab shows no switch: left alone, its
                            // readers redrew at each step of the fade.
                            if !isSelected {
                                $0.contentFaded = false
                                $0.contentShift = 0
                                $0.isPickingProfile = false
                            }
                        }
                        // The opened tab shows at once and the one left
                        // hides at once. A fade read as slow, and a slide
                        // only ever ran on the first switch after launch.
                        .opacity(isSelected ? 1 : 0)
                        // Nothing in or on a tab animates with the switch,
                        // whatever transaction the bar's tap carries.
                        .animation(nil, value: selectedTab)
                        .allowsHitTesting(isSelected)
                        // Hidden SwiftUI buttons still register shortcuts.
                        .disabled(selectedTab == .code && !isSelected)
                        .accessibilityHidden(!isSelected)
                        .transition(.identity)
                }
            }
        }
        .onChange(of: split && path(of: selectedTab).contains(.conversation), initial: true) { _, beside in
            appState.chatShownBesideList = beside
        }
        // The bar floats over the screens instead of insetting them: hiding
        // it for a pushed chat then moves only the bar, not the layout of the
        // chat being pushed. Screens that show it keep a fixed clearance
        // (`tabBarClearance`).
        .overlay(alignment: .bottom) {
            ZStack(alignment: .bottom) {
                // The list set aside for a chat's panel takes its bar with
                // it, as a chat pushed over the list on a phone does.
                if showsFloatingBar {
                    HStack(spacing: 10) {
                        V2CapsuleTabBar(selection: $selectedTab, tabs: barTabs, dotted: dotted, marks: appState.tabMarks)
                        voiceButton(chatVoiceBeside: barChatVoiceBeside)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    .frame(width: canSplit ? V2SplitLayout.listWidth : nil)
                    .frame(width: canSplit && underList ? list.width : nil)
                    // Lists fade out under the bar themselves, as a chat
                    // does under its composer, over their clearance
                    // (`tabBarClearance`): the bar draws no fade of its own,
                    // which across the window covered the chat beside the
                    // list (#1439).
                    .frame(maxWidth: .infinity, alignment: underList ? .leading : .center)
                    // Moving between under the list and centered snaps with
                    // the tab switch, as the screens do, instead of sliding.
                    .animation(nil, value: underList)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        if abs(height - tabBarHeight) > 0.5 { tabBarHeight = height }
                    }
                    .transition(.conduitSlide(edge: .bottom, reduceMotion: reduceMotion))
                }
            }
            .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: showsFloatingBar)
        }
        .overlay {
            if let strip {
                stripTabs(strip, split: split)
            }
        }
        .overlay(alignment: .top) {
            // Animated on its own, so the notice slides in without
            // animating the screen under it.
            ZStack(alignment: .top) {
                if let notice = appState.pinSyncNotice {
                    V2NoticeBanner(notice: notice) { appState.dismissPinSyncNotice(notice.id) }
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .transition(.conduitSlide(edge: .top, reduceMotion: reduceMotion))
                }
            }
            .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: appState.pinSyncNotice)
        }
    }

    /// The tabs and the main button standing in the status strip, at its
    /// foot, clear of the clock and wifi at its top and of iOS's window
    /// controls under them, which reach about 332 pt down the outer screen
    /// (issue 2118): icons only, in the controls' 50 pt column, so the bar
    /// is short enough to leave a gap under them. Any page pushed over
    /// the tab's root on one column hides them, not just a chat or Pulse
    /// as with the floating bar: iOS lays the page's Back and a search
    /// toolbar button out in the same strip, over the tabs and the main
    /// button. Beside the list they stay.
    private func stripTabs(_ strip: V2StatusStrip, split: Bool) -> some View {
        ZStack(alignment: .bottom) {
            if split || path(of: selectedTab).isEmpty {
                VStack(spacing: 12) {
                    V2StripTabBar(selection: $selectedTab,
                                  tabs: tabLayout.layout.bar(selected: selectedTab, without: tabLayout.unavailable),
                                  dotted: dottedTabs(bar: tabLayout.layout.bar(selected: selectedTab, without: tabLayout.unavailable)),
                                  marks: appState.tabMarks,
                                  width: strip.columnWidth)
                    voiceButton(chatVoiceBeside: V2PinnedBotBarLayout.hasChatVoiceBeside(
                        selectedTab: selectedTab,
                        split: split,
                        path: path(of: selectedTab),
                        inRoom: appState.activeRoomSurface != nil,
                        pinnedBotShowsChat: pinnedBotShowsChat,
                        roundButtonBeside: ChatVoiceButtonAction.roundButtonBeside()
                    ))
                        .environment(\.v2MainButtonDiameter, strip.columnWidth)
                }
                .frame(width: strip.columnWidth)
                .padding(strip.edge == .trailing ? .trailing : .leading, strip.columnOuterMargin)
                .padding(.bottom, 6)
                .transition(.conduitSlide(edge: strip.edge == .trailing ? .trailing : .leading, reduceMotion: reduceMotion))
            }
        }
        .animation(ConduitMotion.ease(reduceMotion: reduceMotion), value: path(of: selectedTab).isEmpty)
        .frame(width: strip.width, alignment: strip.edge == .trailing ? .trailing : .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: strip.edge == .trailing ? .bottomTrailing : .bottomLeading)
        // Out past the shell's frame, into the strip itself.
        .ignoresSafeArea(.container, edges: strip.edge == .trailing ? .trailing : .leading)
    }

    /// Room under the floating bar for a screen that shows it: its lists
    /// scroll under the bar and stop above it. The same height whether or
    /// not the bar is up, so pushing or popping a chat never re-lays out
    /// the screen under it.
    /// The clearance is a bar to the lists, so they fade out under the
    /// floating bar (`v2EdgeBar`): the system's soft edge on iOS 26.
    /// With the tabs in a Duo's status strip there's no bar to clear, and
    /// no bottom edge either, as Settings' pages (`V2TabBarClearance`).
    @ViewBuilder
    private func tabBarClearance<Content: View>(_ content: Content) -> some View {
        if barClearance > 0 {
            content.v2EdgeBar(.bottom) {
                Color.clear
                    .frame(height: barClearance)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        } else {
            content
        }
    }

    @ViewBuilder
    private func tabRoot(_ tab: V2Tab, split: Bool, canSplit: Bool, list: V2SplitLayout.ListColumn) -> some View {
        switch tab {
        case .chats where split:
            splitColumns(path: $chatsPath, list: list, offersNewChat: true, hostsSettings: true) {
                tabBarClearance(V2ChatsViewGate(appState: appState).equatable())
            }
        case .bots where split:
            splitColumns(path: $botsPath, list: list, offersNewChat: false, hostsSettings: false) {
                tabBarClearance(V2BotsViewGate(appState: appState).equatable())
            }
        case .chats:
            NavigationStack(path: $chatsPath) {
                // Only the list's own changes redraw it, not the shell's
                // (`V2ShownUpdates`).
                listRoot(tabBarClearance(V2ChatsViewGate(appState: appState).equatable()), alone: canSplit)
                    .windowSideContent()
                    .navigationDestination(for: V2Route.self) { destination($0, alone: canSplit).windowSideContent() }
            }
        case .tasks:
            // Inside the stack, as on Chats and Bots: the lists in it stop
            // above the bar and fade under it. Only the tab's own changes
            // redraw it, not the shell's (`V2ShownUpdates`).
            NavigationStack {
                tabBarClearance(V2TasksViewGate(appState: appState).equatable())
                    .windowSideContent()
            }
        case .bots:
            NavigationStack(path: $botsPath) {
                // A Bot Chat or a room grows out of its portrait
                // (BotZoomDestination).
                listRoot(tabBarClearance(V2BotsViewGate(appState: appState).equatable()), alone: canSplit)
                    .windowSideContent()
                    .environment(\.botZoomNamespace, botZoom)
                    .navigationDestination(for: V2Route.self) { route in
                        destination(route, alone: canSplit)
                            .windowSideContent()
                            // Only straight from Bots Home: under Pulse or
                            // Artifacts the portrait isn't on screen.
                            .modifier(BotZoomDestination(route: route, namespace: botZoom,
                                                         fromHome: botsPath.first == .conversation))
                    }
            }
            // The tapped portrait's chat lands after the push (#1700); a
            // room has landed by its push.
            .onChange(of: appState.botZoomOpenKey) { _, open in
                appState.botZoom.opened(open)
            }
            // The tapped portrait's chat has left: the next open pushes.
            .onChange(of: botsPath) { old, path in
                if path == [.conversation], !old.contains(.conversation) {
                    appState.botZoom.pushed(open: appState.botZoomOpenKey)
                } else if !path.contains(.conversation) {
                    appState.botZoom.left()
                }
            }
        case .pulse where split:
            splitColumns(path: $pulsePath, list: list, offersNewChat: false, hostsSettings: false) {
                tabBarClearance(V2PulsePageGate(appState: appState).equatable())
            }
        case .pulse:
            // The page is the tab's root, over the bar as a list is; a chat
            // opened from a card is pushed over it.
            NavigationStack(path: $pulsePath) {
                listRoot(tabBarClearance(V2PulsePageGate(appState: appState).equatable()), alone: canSplit)
                    .windowSideContent()
                    .navigationDestination(for: V2Route.self) { destination($0, alone: canSplit).windowSideContent() }
            }
        case .artifacts where split:
            splitColumns(path: $artifactsPath, list: list, offersNewChat: false, hostsSettings: false) {
                tabBarClearance(V2ArtifactsPageGate(appState: appState).equatable())
            }
        case .artifacts:
            NavigationStack(path: $artifactsPath) {
                listRoot(tabBarClearance(V2ArtifactsPageGate(appState: appState).equatable()), alone: canSplit)
                    .windowSideContent()
                    .navigationDestination(for: V2Route.self) { destination($0, alone: canSplit).windowSideContent() }
            }
        case .inbox where split:
            splitColumns(path: $inboxPath, list: list, offersNewChat: false, hostsSettings: false) {
                tabBarClearance(V2InboxPageGate(appState: appState).equatable())
            }
        case .inbox:
            NavigationStack(path: $inboxPath) {
                listRoot(tabBarClearance(V2InboxPageGate(appState: appState).equatable()), alone: canSplit)
                    .windowSideContent()
                    .navigationDestination(for: V2Route.self) { destination($0, alone: canSplit).windowSideContent() }
            }
        case .code:
            CodeTab(appState: appState, chooseWorkspace: {
                visitedTabs.insert(.chats)
                selectTab(.chats)
            })
                .padding(.bottom, barClearance)
                .windowSideContent()
        case .pages:
            // A page of its own, as Tasks is: no chat is pushed over it.
            NavigationStack {
                listRoot(tabBarClearance(V2PagesPageGate(appState: appState).equatable()), alone: canSplit)
                    .windowSideContent()
            }
        case .places where split:
            splitColumns(path: $placesPath, list: list, offersNewChat: false, hostsSettings: false) {
                tabBarClearance(V2PlacesPageGate(appState: appState).equatable())
            }
        case .places:
            // Its places are pushed over it, and a chat opened from one of
            // them over that, so Back walks the same way.
            NavigationStack(path: $placesPath) {
                listRoot(tabBarClearance(V2PlacesPageGate(appState: appState).equatable()), alone: canSplit)
                    .windowSideContent()
                    .navigationDestination(for: V2Route.self) { destination($0, alone: canSplit).windowSideContent() }
            }
        case .studio:
            // Studio's own stack, with its films pushed in it; no Close as a tab.
            tabBarClearance(V2StudioScreen(appState: appState, inTab: true))
        case .pinnedBot:
            V2PinnedBotTab()
                .environment(\.v2TabBarClearance, V2PinnedBotBarLayout.pinnedConversationClearance(
                    tabBarHeight: tabBarHeight,
                    hasStatusStrip: statusStrip != nil,
                    pinnedBotShowsChat: pinnedBotShowsChat,
                    pinnedComposerActive: pinnedComposerActive
                ))
                .onPreferenceChange(V2ComposerExpandedKey.self) { expanded in
                    if pinnedComposerExpanded != expanded { pinnedComposerExpanded = expanded }
                }
                .onPreferenceChange(V2ComposerTypingKey.self) { typing in
                    if pinnedComposerTyping != typing { pinnedComposerTyping = typing }
                }
        case .settings:
            // Settings puts the clearance inside its own stack, on its home
            // and on every page it pushes (`v2TabBarClearance()`).
            V2SettingsTabGate(appState: appState, linkValue: settingsLink, link: $settingsLink).equatable()
                .environment(\.v2TabBarClearance, barClearance)
        }
    }

    /// A Chats or Bots list, or a page it pushes, in one column. `alone` is
    /// a wide window whose user hid the list beside the chat: the list
    /// keeps to a readable column rather than running the window's width.
    /// Inside the stack, so a chat pushed over it keeps its own width.
    @ViewBuilder
    private func listRoot<Content: View>(_ content: Content, alone: Bool) -> some View {
        if alone {
            content.readableContentWidth(ReadableWidth.list)
        } else {
            content
        }
    }

    /// A wide window's Chats or Bots: the list column, with the pages it
    /// pushes (a project, Artifacts), and the open chat beside it. The tab's
    /// path stays the one a phone's stack follows, the conversation last
    /// in it, so every route in and out of a chat works the same; only the
    /// list's own stack leaves the conversation out.
    /// `hostsSettings`: Chats, whose chat column also holds Settings while
    /// that tab is picked. It stays mounted once opened, as a hidden tab
    /// does, so its pushed page survives a trip to a chat and back.
    /// The line between the columns drags the list's width (#1487).
    private func splitColumns<Root: View>(
        path: Binding<[V2Route]>,
        list column: V2SplitLayout.ListColumn,
        offersNewChat: Bool,
        hostsSettings: Bool,
        @ViewBuilder root: () -> Root
    ) -> some View {
        let list = root()
        let showsSettings = hostsSettings && selectedTab == .settings
        // The room for a chat kept beside the open one, and that chat
        // while the column shows a chat for it to sit beside.
        // None either side of a book's crease: each half holds one column.
        let besideWidth = column.meetsAtFold ? nil : V2SplitLayout.besideChatWidth(chatRoom: (layoutWidth ?? 0) - column.width - 1)
        let besideChat = V2SplitLayout.showsBesideChat(
            path: path.wrappedValue, showsSettings: showsSettings, inRoom: appState.activeRoomSurface != nil
        ) ? appState.besideChat : nil
        let besideShown = besideChat == nil ? nil : besideWidth
        return HStack(spacing: 0) {
            NavigationStack(path: V2SplitLayout.listPath(path)) {
                list
                    .leadingColumnContent()
                    .navigationDestination(for: V2Route.self) { route in
                        Group {
                            if route == .pulse {
                                tabBarClearance(V2PulsePageGate(appState: appState, root: false).equatable())
                                    // As `destination`'s routes do: the list's wait ends as it goes.
                                    .onDisappear { NotificationCenter.default.post(name: V2ShownUpdates.routeLeft, object: nil) }
                            } else {
                                destination(route)
                            }
                        }
                        .leadingColumnContent()
                    }
            }
            .frame(width: column.width)
            // Set aside for the chat's panel: kept, so its stack and
            // scroll survive, but neither seen nor reached.
            .opacity(column.isSetAside ? 0 : 1)
            .allowsHitTesting(!column.isSetAside)
            .accessibilityHidden(column.isSetAside)
            // A chat's row offers Open Beside where the window has the room.
            .environment(\.v2BesideChatFits, besideWidth != nil)
            // The list's screens take the window's leading inset, never
            // its trailing one (`leadingColumnContent`), and keep to the
            // column's width.
            .transformEnvironment(\.windowSideInsets) { $0 = $0?.reaching(.leading, width: column.width) }
            // Each column's backdrop stays in its own column.
            .v2ClippedToColumn(outerEdge: .leading)
            if let crease = column.crease {
                // The columns meet at a book's crease: nothing to drag.
                V2FoldCrease(width: crease)
            } else if !column.isSetAside {
                ColumnDivider(
                    widths: V2SplitLayout.listWidths,
                    width: column.width,
                    room: column.room,
                    columnEdge: .leading,
                    label: AppLocalization.string("Chat list width"),
                    stored: $storedListWidth,
                    live: $draggedListWidth
                )
            }
            ZStack {
                Group {
                    if path.wrappedValue.contains(.conversation) {
                        NavigationStack {
                            V2ConversationScreen()
                                .windowSideContent()
                        }
                        // Pushed or popped on a phone, VoiceOver follows; beside
                        // the list the column says so itself, opening or closing.
                        .onAppear {
                            UIAccessibility.post(notification: .screenChanged, argument: nil)
                        }
                        .onDisappear {
                            UIAccessibility.post(notification: .screenChanged, argument: nil)
                        }
                    } else {
                        V2SplitPlaceholder(offersNewChat: offersNewChat, tab: selectedTab)
                    }
                }
                .opacity(showsSettings ? 0 : 1)
                .allowsHitTesting(!showsSettings)
                .accessibilityHidden(showsSettings)
                if hostsSettings, showsSettings || visitedTabs.contains(.settings) {
                    // No bar under this column: the bar sits under the list.
                    V2SettingsTabGate(appState: appState, linkValue: settingsLink, link: $settingsLink).equatable()
                        .environment(\.v2TabBarClearance, 0)
                        .transformEnvironment(\.v2Shell) {
                            $0.isTabActive = showsSettings
                            // Its own root: a page over the list doesn't cover it.
                            $0.isRootCovered = false
                        }
                        .opacity(showsSettings ? 1 : 0)
                        .allowsHitTesting(showsSettings)
                        .accessibilityHidden(!showsSettings)
                }
            }
            .animation(nil, value: selectedTab)
            // The chat's column (and Settings in it) takes the window's
            // trailing inset, never its leading one, and keeps to the room
            // the list and the line between them leave.
            .transformEnvironment(\.windowSideInsets) { insets in
                // With a chat kept beside it, that pane has the window's edge.
                // Set aside, the list leaves it the window's leading edge too.
                let edges: HorizontalEdge.Set = column.isSetAside ? [.leading, .trailing] : .trailing
                insets = insets?.reaching(besideShown == nil ? edges : [], width: insets?.width.map {
                    $0 - column.width - (column.isSetAside ? 0 : column.crease ?? 1) - (besideShown.map { $0 + 1 } ?? 0)
                })
            }
            .v2ClippedToColumn(outerEdge: .trailing)
            if let besideChat, let besideShown {
                // The chat kept beside the open one (all-live stage 2).
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: 1)
                    .ignoresSafeArea(edges: .vertical)
                V2BesideChatPane(chat: besideChat)
                    .frame(width: besideShown)
                    .transformEnvironment(\.windowSideInsets) { $0 = $0?.reaching(.trailing, width: besideShown) }
                    .v2ClippedToColumn(outerEdge: .trailing)
            }
        }
    }

    /// `alone`: a wide window with the list hidden, where the list's pages
    /// keep to its readable column (`listRoot`); a chat caps itself.
    @ViewBuilder
    private func destination(_ route: V2Route, alone: Bool = false) -> some View {
        routeView(route, alone: alone)
            // The list it covered waits for this to draw and read after a
            // pop (`V2ShownUpdates.routeLeft`).
            .onDisappear { NotificationCenter.default.post(name: V2ShownUpdates.routeLeft, object: nil) }
    }

    @ViewBuilder
    private func routeView(_ route: V2Route, alone: Bool) -> some View {
        switch route {
        case .conversation:
            // Never a tab's held updates: a chat pushed over Bots Home
            // covers it, and its faces follow AppState.
            V2ConversationScreen()
                .environment(\.v2ShownUpdates, nil)
        case .project(let project):
            listRoot(tabBarClearance(V2ProjectPage(project: project, appState: appState)), alone: alone)
        case .artifacts:
            listRoot(tabBarClearance(V2ArtifactsPageGate(appState: appState, root: false).equatable()), alone: alone)
        case .inbox:
            listRoot(tabBarClearance(V2InboxPageGate(appState: appState, root: false).equatable()), alone: alone)
        case .pages:
            listRoot(tabBarClearance(V2PagesPageGate(appState: appState, root: false).equatable()), alone: alone)
        case .pulse:
            // Full screen on a phone, as a chat is: its reply box sits where
            // the tabs were. Split, the list column keeps the bar (`splitColumns`).
            V2PulsePageGate(appState: appState, root: false).equatable()
        }
    }

    // MARK: - Conversation routing

    /// Pushes the conversation: in Bots when a bot's chat (its Bot Chat or
    /// one of its workstreams) opened while Bots shows, otherwise in
    /// Sessions. Only one tab ever holds it, since both would show the same
    /// active session.
    /// `ordinary`: the chat on its way is an ordinary one whatever the
    /// conversation on hand is (a new chat out of a room).
    private func openConversation(ordinary: Bool = false) {
        let target = V2Tab.conversationTab(
            selected: selectedTab,
            isBotsChat: !ordinary && appState.placesConversationAsBotChat,
            fromBotsPage: !ordinary && (botsPath.last == .pulse || botsPath.last == .artifacts || botsPath.last == .inbox),
            fromPageTab: !ordinary
        )
        appState.botChatOpeningPlaced()
        // The push itself, before the path moves: paired with the
        // destination's "Conversation appeared" in a device trace, and with
        // the "Chat open" interval AppState already runs.
        ResponsivenessSignposts.signposter.emitEvent("Chat pushed")
        // Only the target holds it.
        for tab in V2Tab.chatTabs where tab != target && path(of: tab).contains(.conversation) {
            changePath(of: tab) { routes in routes.removeAll { $0 == .conversation } }
        }
        if path(of: target).last != .conversation {
            // A chat opened from a page over another chat (Pulse) moves to
            // the top instead of showing twice in the stack.
            changePath(of: target) { routes in
                routes.removeAll { $0 == .conversation }
                routes.append(.conversation)
            }
        }
        visitedTabs.insert(target)
        selectTab(target)
    }

    /// Cron runs stay out of the All list (SidebarSourceRows): Scheduled
    /// lists them, at the top of Chats rather than behind an open chat.
    private func showScheduledRuns() {
        // The Chats filter and its Sessions/Projects switch (V2ChatsView):
        // Projects would hide the runs.
        UserDefaults.standard.set(V2SessionFilter.scheduled.rawValue, forKey: V2ChatsView.filterKey)
        UserDefaults.standard.set("sessions", forKey: V2ChatsView.presentationKey)
        // The list itself: not a chat, a project or Artifacts over it.
        chatsPath.removeAll()
        visitedTabs.insert(.chats)
        selectTab(.chats)
        // The filter draws the cron-session rows, and the list's routine poll
        // reuses a cached cron read for up to five minutes
        // (SessionCatalogCache.cronRefreshInterval), so a run that
        // finished since Chats last read would be missing from the list this
        // tap asks for. Read the newest page and the cron rows on the tap,
        // forcing both: older pages wait for the history's own interval, so a
        // tap is not the pull's full walk.
        Task { await appState.refreshNewestSessionCatalogPage() }
    }

    /// Off Pulse's tab on a dashboard that stopped serving it, to the first
    /// tab left; a chat opened from it keeps the tab until Back.
    private func leavePulseTabIfEmpty() {
        guard selectedTab == .pulse, pulsePath.isEmpty else { return }
        let next = tabLayout.layout.first(without: tabLayout.unavailable.union([.pulse]))
        visitedTabs.insert(next)
        selectTab(next)
    }

    private func leaveInboxTabIfEmpty() {
        guard selectedTab == .inbox, inboxPath.isEmpty else { return }
        let next = tabLayout.layout.first(without: tabLayout.unavailable.union([.inbox]))
        visitedTabs.insert(next)
        selectTab(next)
    }

    /// A room waiting to reopen from Inbox moves to Chats once the server
    /// says there is no Inbox, keeping the room and the path it opened
    /// under. Changing tabs alone would read as "left the launch" and give
    /// the room up (`giveUpRoomIfLeft`).
    private func movePendingInboxLaunchOffUnsupportedTab() {
        guard let launch = roomToReopen, launch.tab == .inbox else { return }
        roomToReopen = V2ReopenedConversation.Launch(tab: .chats, path: launch.path, roomID: launch.roomID)
        if selectedTab == .inbox {
            visitedTabs.insert(.chats)
            selectTab(.chats)
        }
    }

    private func selectTab(_ tab: V2Tab) {
        guard selectedTab != tab else { return }
        programmaticTab = tab
        selectedTab = tab
    }

    private func closeConversation() {
        switch selectedTab {
        case .chats:
            appState.botZoom.left()
            if chatsPath.last == .conversation { chatsPath.removeLast() }
        case .bots:
            // The zoom stays armed through the pop, so the chat shrinks back
            // into its portrait; the path's change lets it go after
            // (build 248: clearing it first made Back a plain pop).
            if botsPath.last == .conversation { botsPath.removeLast() } else { appState.botZoom.left() }
        case .pulse, .artifacts, .inbox, .places:
            appState.botZoom.left()
            if conversationVisible { changePath(of: selectedTab) { $0.removeLast() } }
        case .tasks, .settings, .pages, .studio, .code, .pinnedBot:
            appState.botZoom.left()
        }
    }

    // MARK: - Profile switching

    /// Content slides out toward the side the picked profile isn't on (a
    /// profile to the right in the strip pushes content left, like turning a
    /// page), the profile switches, and the new profile's sessions slide in
    /// from the other side (with the backdrop glow in its color). Under
    /// Reduce Motion it only fades.
    private func pickProfile(_ profile: String, haptic: Bool = true, callEndAccepted: Bool = false, leavesAll: Bool = false) {
        // A switch takes a moment on a real dashboard: a tap meanwhile (its
        // fade-out included) is kept rather than dropped, and the last one
        // goes once it ends.
        if appState.isProfileSwitching || isPickingProfile {
            // A pick from under All (an accepted call question among them)
            // turns All off when it goes.
            queuedProfilePick.tap(profile, dashboardID: appState.activeDashboardID, leavesAll: leavesAll)
            if haptic { Haptics.medium() }
            // The profile showing is on its way out: its chats leave now
            // rather than stay tappable until the kept pick goes.
            withAnimation(ConduitMotion.fadeOut) { contentFaded = true }
            return
        }
        // This tap is the newest: a pick still kept from a switch that
        // just ended elsewhere no longer goes.
        queuedProfilePick = V2QueuedProfilePick()
        guard profile != appState.activeProfile else { return }
        // The switch would end a call running: ask first (issue 2390); a
        // live call that goes on across it (all-live stage 2) doesn't. A
        // pick from under All leaves All on until the user accepts, so
        // Cancel leaves the list as it was.
        if !callEndAccepted && appState.isCallEndingProfileSwitch {
            if haptic { Haptics.medium() }
            appState.switchEndingCall(to: appState.profileDisplayName(profile), profileOnly: true, pending: &pendingCallEndingSwitch) {
                // All goes off as the accepted switch starts, below, and
                // comes back if it doesn't land.
                pickProfile(profile, haptic: false, callEndAccepted: true, leavesAll: leavesAll)
            }
            return
        }
        if haptic { Haptics.medium() }
        // A pick from under All leaves it as the switch starts; a call that
        // rings in during the fade-out puts it back for the question below.
        // A pick from another tab (no All chip there) leaves All alone.
        let leftAll = leavesAll && appState.isAllProfilesChatsOn
        let pickDashboardID = appState.activeDashboardID
        if leftAll { appState.setAllProfilesChatsOn(false) }
        isPickingProfile = true
        isFadingOutForPick = true
        profileSwitchToken &+= 1
        let token = profileSwitchToken
        let distance = reduceMotion ? 0 : Self.profileSwitchDistance * profileSwitchDirection(to: profile)
        withAnimation(ConduitMotion.fadeOut) {
            contentFaded = true
            contentShift = -distance
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(ConduitMotion.fadeOutDuration))
            // Only a newer strip pick moves the token, and it owns
            // isPickingProfile from then on.
            guard token == profileSwitchToken else { return }
            isFadingOutForPick = false
            // Out of sight, content moves to the side it arrives from.
            withTransaction(Transaction(animation: nil)) { contentShift = distance }
            var target = profile
            var targetDashboardID = pickDashboardID
            // Whether the pick going ahead came from under All: this pick's
            // own, or a newer tap's when it was made on another dashboard
            // (this pick's All never touched that one).
            var targetLeavesAll = leftAll
            // A tap in the fade-out is the latest word: back on the profile
            // already showing means no switch at all, another one replaces
            // this target.
            if queuedProfilePick.profile != nil {
                let nextLeavesAll = queuedProfilePick.leavesAll
                guard let next = queuedProfilePick.take(
                    landedOn: appState.activeProfile,
                    dashboardID: appState.activeDashboardID
                ) else {
                    isPickingProfile = false
                    fadeContentBackIn()
                    return
                }
                target = next
                // The newer tap was made on the dashboard showing now.
                targetDashboardID = appState.activeDashboardID
                if targetDashboardID != pickDashboardID { targetLeavesAll = nextLeavesAll }
            }
            // Another dashboard opened in the fade-out (a notification, a
            // widget): a profile picked on the old one means nothing here,
            // so the pick is dropped, as a kept one is.
            guard appState.activeDashboardID == targetDashboardID else {
                isPickingProfile = false
                fadeContentBackIn()
                return
            }
            // A switch started elsewhere (CarPlay) in the fade-out would
            // refuse this one: it waits behind it.
            if appState.isProfileSwitching {
                // Only on the dashboard the pick was made on: another one
                // keeps its own All. The kept pick stays with the dashboard
                // it was made on (dropped on any other) and carries its own
                // All flag. The queue is empty here: any tap kept in the
                // fade-out became `target` above.
                // All stays as it was until the kept pick goes ahead.
                if leftAll, appState.activeDashboardID == pickDashboardID {
                    appState.setAllProfilesChatsOn(true)
                }
                queuedProfilePick.tap(target, dashboardID: targetDashboardID, leavesAll: targetLeavesAll)
                isPickingProfile = false
                return
            }
            // A call that rang in during the fade-out wasn't asked about:
            // the content comes back with All as it was, and the pick asks
            // first (issue 2390), so Cancel leaves the list unchanged.
            if !callEndAccepted && appState.isCallEndingProfileSwitch {
                if leftAll, appState.activeDashboardID == pickDashboardID {
                    appState.setAllProfilesChatsOn(true)
                }
                isPickingProfile = false
                fadeContentBackIn()
                pickProfile(target, haptic: false, leavesAll: targetLeavesAll)
                return
            }
            // A newer tap from under All on another dashboard leaves All
            // there as its switch starts. Defensive: no tap carries that
            // today (the bar clears All as it's tapped, and the Tasks and
            // Settings strips have no All chip), so nothing reaches it.
            var targetLeftAll = leftAll && targetDashboardID == pickDashboardID
            if targetDashboardID != pickDashboardID, targetLeavesAll, appState.isAllProfilesChatsOn {
                appState.setAllProfilesChatsOn(false)
                targetLeftAll = true
            }
            await appState.switchProfile(to: target)
            guard token == profileSwitchToken else { return }
            // A switch that didn't land (the connection dropped) leaves All
            // as it was on the dashboard it switched on, whichever tap left
            // it there: another one picked meanwhile keeps its own All. A
            // newer tap kept meanwhile left All for good, so it stays off
            // for that one; a kept tap that asks for no switch (the profile
            // showing) doesn't (#2628's review).
            let didntLand = targetLeftAll && appState.activeDashboardID == targetDashboardID
                && appState.activeProfile != target
            isPickingProfile = false
            // A tap kept during this switch goes now, with the content
            // still out of sight.
            let nextLeavesAll = queuedProfilePick.leavesAll
            let next = queuedProfilePick.take(
                landedOn: appState.activeProfile,
                dashboardID: appState.activeDashboardID
            )
            if didntLand, next == nil {
                appState.setAllProfilesChatsOn(true)
            }
            if let next {
                pickProfile(next, haptic: false, leavesAll: nextLeavesAll)
                // It started its own switch, which brings the content back.
                guard token == profileSwitchToken else { return }
            }
            fadeContentBackIn()
        }
    }

    private static let profileSwitchDistance: CGFloat = 44

    /// 1 when the picked profile sits right of the current one in the strip,
    /// -1 when left. The strip mirrors right to left; the offset doesn't.
    private func profileSwitchDirection(to profile: String) -> CGFloat {
        let profiles = appState.profiles
        guard let from = profiles.firstIndex(of: appState.activeProfile),
              let to = profiles.firstIndex(of: profile) else { return 1 }
        let later: CGFloat = layoutDirection == .rightToLeft ? -1 : 1
        return to < from ? -later : later
    }

    private func fadeContentBackIn() {
        guard contentFaded else { return }
        withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) {
            contentFaded = false
            contentShift = 0
        }
    }
}

/// A tab's content during a profile switch: faded and shifted as the shell
/// says. Offset and opacity only, so the move costs no layout.
struct V2ProfileSwitchContent: ViewModifier {
    @Environment(\.v2Shell) private var shell

    func body(content: Content) -> some View {
        content
            .opacity(shell.contentFaded ? 0 : 1)
            .offset(x: shell.contentShift)
            // Out of sight, the old profile's rows take no taps.
            .allowsHitTesting(!shell.contentFaded)
            .accessibilityHidden(shell.contentFaded)
    }
}

extension View {
    func v2ProfileSwitchContent() -> some View {
        modifier(V2ProfileSwitchContent())
    }
}

// MARK: - Split

/// A wide window (an iPad, or a wide iPad window in Split View or Stage
/// Manager) shows Chats and Bots as two columns: the list, and the open
/// chat beside it. It follows the window's width rather than the device,
/// so a narrow iPad window, or an unfolded iPhone Duo, keeps the phone's
/// one column. The user can hide the list on a wide window too
/// (`V2ChatListPreference`).
/// The profile tapped in the strip (or picked in CarPlay's agent list)
/// while a switch is running. Only the last tap counts; once the switch
/// ends, it goes there, unless that's where the switch landed.
struct V2QueuedProfilePick: Equatable {
    private(set) var profile: String?
    /// The dashboard the tap was made on: a profile name means nothing on
    /// another one.
    private(set) var dashboardID: UUID?
    /// The pick came from under the All chip and All is still on: it goes
    /// off when the pick goes ahead.
    private(set) var leavesAll = false

    mutating func tap(_ profile: String, dashboardID: UUID?, leavesAll: Bool = false) {
        self.profile = profile
        self.dashboardID = dashboardID
        self.leavesAll = leavesAll
    }

    /// The profile to switch to now that the switch ended on `landed`, on
    /// the dashboard `dashboardID`.
    mutating func take(landedOn landed: String, dashboardID: UUID?) -> String? {
        defer {
            profile = nil
            self.dashboardID = nil
            leavesAll = false
        }
        guard self.dashboardID == dashboardID else { return nil }
        return profile == landed ? nil : profile
    }
}

extension View {
    /// A leading column's screens (the split window's Chats or Bots list
    /// and the pages it pushes, the drawer shell's persistent sidebar)
    /// inside the column's own navigation stack. The column never reaches
    /// the window's trailing edge, but UIKit can still hand its stack the
    /// window's trailing safe area: an iPhone Duo's inner screen gave the
    /// 375 pt list its 84 pt side status bar, the list's bar no longer fit
    /// in what was left, and centering the overflow cut the profile pill,
    /// section headers and row icons off on the left (#1765). The screen
    /// takes the column's share of the window's safe area, the leading
    /// side's only (`windowSideContent`), and keeps to the column's
    /// leading edge. Where no shell read the window's (nil), it still
    /// drops the trailing inset.
    func leadingColumnContent() -> some View {
        modifier(LeadingColumnContent())
    }
}

private struct LeadingColumnContent: ViewModifier {
    @Environment(\.windowSideInsets) private var insets

    func body(content: Content) -> some View {
        content
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .ignoresSafeArea(.container, edges: insets == nil ? Edge.Set.trailing : Edge.Set())
            .windowSideContent()
    }
}

private extension View {
    /// Clips a split window's column at the divider: its backdrop still
    /// runs under the window's safe areas (the home indicator, a landscape
    /// status bar or sensor) at the top, bottom and its `outerEdge`, as a
    /// one-column screen's does. `clipped()` stopped it at the safe area:
    /// black bars along the bottom and side of an iPhone Duo's inner
    /// screen, on every tab split in columns.
    func v2ClippedToColumn(outerEdge: HorizontalEdge) -> some View {
        let outer: Edge.Set = outerEdge == .leading ? .leading : .trailing
        return mask {
            Rectangle().ignoresSafeArea(edges: outer.union(.vertical))
        }
    }
}

enum V2SplitLayout {
    /// The list column: the narrowest iPhone's width, which every V2 list
    /// screen already fits.
    static let listWidth: CGFloat = 375
    /// The least room the chat keeps beside the list.
    static let minimumChatWidth: CGFloat = 430
    /// The list column's widths as the user drags it (#1487): from the
    /// standard width, which the tab bar under it needs, to about half
    /// again as wide. A window splits at the standard width whatever the
    /// user's, so widening the list never takes the split away.
    static let listWidths = ColumnWidth(key: "conduit.v2.chatListWidth", standard: listWidth, minimum: listWidth, maximum: 560)

    /// The list's column in a window: the user's width, less when the
    /// window leaves the chat beside it less than its least width. A
    /// window with room for Artifacts beside a chat at the list's standard
    /// width keeps that room whatever the list's width, open or not, so
    /// widening the list never takes the panel away and the list doesn't
    /// jump as a chat or the panel opens.
    /// `dragged`: the width while the line is dragged, already within the
    /// room.
    struct ListColumn: Equatable {
        let width: CGFloat
        /// The widest the list can be in this window.
        let room: CGFloat
        /// A Duo half open as a book (issue 3593): the crease between the
        /// columns, which the list's half ends at and the chat's starts
        /// after. Nil on any other window, and while the list is set aside.
        let crease: CGFloat?
        /// Half open as a book, the chat's Work or Artifacts panel takes
        /// the other half, so the list steps aside while it shows.
        let isSetAside: Bool

        /// `fold`: the halves either side of a book's crease, which the
        /// columns meet at whatever the user dragged; `setAside`: the
        /// chat's panel wants the list's half.
        init(window: CGFloat, stored: Double, dragged: CGFloat? = nil, fold: WindowFold.Halves? = nil, setAside: Bool = false) {
            if let fold {
                width = setAside ? 0 : fold.leading
                room = width
                crease = setAside ? nil : fold.crease
                isSetAside = setAside
                return
            }
            crease = nil
            isSetAside = false
            let keeping = V2SplitLayout.chatKeeps(window: window)
            let room = window - keeping - 1
            self.room = room
            // A window that narrows mid-drag still leaves the chat its room.
            width = dragged.map { max(V2SplitLayout.listWidths.minimum, min($0, room)) }
                ?? V2SplitLayout.listWidths.resolved(stored, window: window, keeping: keeping)
        }

        /// Whether the columns meet at a fold rather than at a line the
        /// user drags (or the list is set aside for the chat's panel).
        var meetsAtFold: Bool { crease != nil || isSetAside }
    }

    /// What the chat beside the list keeps in a window: its least width,
    /// and Artifacts' standard width too where the panel fits beside a
    /// chat at the list's standard width.
    static func chatKeeps(window: CGFloat) -> CGFloat {
        ChatSidePanel.fits(width: window - listWidth - 1)
            ? minimumChatWidth + ChatSidePanel.widths.standard + 1
            : minimumChatWidth
    }

    static func isSplit(width: CGFloat) -> Bool {
        width >= listWidth + 1 + minimumChatWidth
    }

    /// The least width of a chat kept beside the open one.
    static let minimumBesideChatWidth: CGFloat = 340

    /// How wide a chat kept beside the open one is, in the room the list
    /// leaves (`chatRoom`): half of it, less where the open chat would
    /// fall under its own least width. Nil where the two don't both fit,
    /// as on an iPhone or a narrow window.
    static func besideChatWidth(chatRoom: CGFloat) -> CGFloat? {
        let width = min((chatRoom - 1) / 2, chatRoom - 1 - minimumChatWidth).rounded(.down)
        return width >= minimumBesideChatWidth ? width : nil
    }

    /// Whether the chat column shows a chat for another to sit beside: not
    /// the placeholder, Settings in the column, or a group room.
    static func showsBesideChat(path: [V2Route], showsSettings: Bool, inRoom: Bool) -> Bool {
        path.contains(.conversation) && !showsSettings && !inRoom
    }

    /// Whether a wide window shows the list: as the user set it, and
    /// always on a Duo half open as a book, so no chat spans the crease
    /// (issue 3593); hidden again flat.
    static func showsList(userBeside: Bool, fold: WindowFold.Halves?) -> Bool {
        userBeside || fold != nil
    }

    /// Split, unless the user hid the list: then a wide window keeps one
    /// column, the chat pushed over the list as on a phone.
    static func isSplit(width: CGFloat, showsList: Bool) -> Bool {
        showsList && isSplit(width: width)
    }

    /// Split, with a chat open beside the list that shows its own voice
    /// button, by the composer or, on a Mac, in its header (a group room
    /// has none): the list column's voice buttons step aside for it.
    static func hasChatVoiceBeside(split: Bool, path: [V2Route], inRoom: Bool) -> Bool {
        split && path.contains(.conversation) && !inRoom
    }

    /// The bar sits under the list column only where there is one: Chats
    /// and Bots, split, and Settings beside the Chats list. Tasks, Pages,
    /// Pinned Bot and a list shown alone, center it under the screen.
    static func tabBarUnderList(split: Bool, tab: V2Tab) -> Bool {
        split && tab != .tasks && tab != .pages && tab != .pinnedBot
    }

    /// Split, Settings opens in the chat's column with the Chats list kept
    /// beside it, rather than alone across the window.
    static func settingsBesideList(split: Bool) -> Bool {
        split
    }

    /// The list column's stack: the tab's path without the conversation,
    /// which shows beside it. A page pushed or popped in the column keeps
    /// the conversation at the end of the tab's path.
    static func listPath(_ path: Binding<[V2Route]>) -> Binding<[V2Route]> {
        Binding {
            listRoutes(path.wrappedValue)
        } set: { routes, transaction in
            withTransaction(transaction) {
                path.wrappedValue = tabRoutes(listing: routes, keepsConversation: path.wrappedValue.contains(.conversation))
            }
        }
    }

    /// Whether the tab's list column shows chat rows: the list, or a
    /// project's page, on top of its stack. Split, a chat beside the column
    /// doesn't cover it; one column, the chat covers whatever is under it.
    static func showsChatRows(split: Bool, path: [V2Route]) -> Bool {
        switch (split ? listRoutes(path) : path).last {
        case nil, .project?: return true
        case .conversation?, .artifacts?, .pulse?, .inbox?, .pages?: return false
        }
    }

    /// What the list marks as open beside it: a group room takes the
    /// chat's place without changing the open chat, so its row is marked
    /// rather than the chat's.
    static func openBeside(chatBeside: Bool, roomID: String?) -> V2OpenBeside {
        guard chatBeside else { return .nothing }
        return roomID.map(V2OpenBeside.room) ?? .chat
    }

    static func listRoutes(_ path: [V2Route]) -> [V2Route] {
        path.filter { $0 != .conversation }
    }

    static func tabRoutes(listing routes: [V2Route], keepsConversation: Bool) -> [V2Route] {
        let list = listRoutes(routes)
        return keepsConversation ? list + [.conversation] : list
    }
}

/// What a split window's chat column shows, for the list beside it to
/// mark (#1363). The environment holds nil off a split window, where the
/// list never shows beside what it opened.
enum V2OpenBeside: Equatable {
    /// The placeholder, or Settings in the chat's column.
    case nothing
    /// The open chat (`activeSessionId`), a Bot Chat included.
    case chat
    /// A group room, by its id.
    case room(String)
}

private struct V2BesideChatFitsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// A split window has the room for a chat kept beside the open one
    /// (`V2SplitLayout.besideChatWidth`): a chat's row offers Open Beside.
    var v2BesideChatFits: Bool {
        get { self[V2BesideChatFitsKey.self] }
        set { self[V2BesideChatFitsKey.self] = newValue }
    }
}

private struct V2OpenBesideKey: EnvironmentKey {
    static let defaultValue: V2OpenBeside? = nil
}

extension EnvironmentValues {
    var v2OpenBeside: V2OpenBeside? {
        get { self[V2OpenBesideKey.self] }
        set { self[V2OpenBesideKey.self] = newValue }
    }
}

/// How a list row marks the conversation it opens.
enum V2RowSelection: Equatable {
    case none
    /// One column: the faint shade a phone's Chats row has long kept for
    /// the open chat.
    case faint
    /// Beside the open chat on a split window: picked out at a glance, so
    /// nobody has to match the chat's title to the list (#1363).
    case open

    /// A chat's row. `isActive`: it is the open chat. `faintAlone`: a row
    /// that keeps the faint shade in one column (Chats and project rows;
    /// a bot's row never had one).
    static func chat(isActive: Bool, beside: V2OpenBeside?, faintAlone: Bool = true) -> V2RowSelection {
        guard let beside else { return isActive && faintAlone ? .faint : .none }
        return isActive && beside == .chat ? .open : .none
    }

    /// A group room's row, marked only while the room shows beside it.
    static func room(_ roomID: String, beside: V2OpenBeside?) -> V2RowSelection {
        beside == .room(roomID) ? .open : .none
    }
}

/// The open conversation's row beside the list: a rounded accent tint with
/// a fine accent edge, as the persistent sidebar marks it. A shape behind
/// the row, so it never reads as the gold unread dot or the Running
/// spinner on it.
struct V2OpenRowHighlight: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color.conduitAccent.opacity(0.13))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.conduitAccent.opacity(0.32), lineWidth: 1)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .accessibilityHidden(true)
    }
}

extension View {
    /// A list row's background for its selection. The row adds VoiceOver's
    /// Selected to its own element (`v2SelectedTrait`).
    func v2RowSelection(_ selection: V2RowSelection) -> some View {
        background {
            switch selection {
            case .open: V2OpenRowHighlight()
            case .faint: Color.primary.opacity(0.05)
            case .none: EmptyView()
            }
        }
    }

    /// Selected, for VoiceOver, on the open conversation's row beside the
    /// list. After the row's own accessibility element.
    func v2SelectedTrait(_ selection: V2RowSelection) -> some View {
        accessibilityAddTraits(selection == .open ? .isSelected : [])
    }
}

/// The chat column with no chat open.
private struct V2SplitPlaceholder: View {
    @EnvironmentObject private var appState: AppState
    /// Chats offers a new chat here; Bots opens a bot's from its list.
    let offersNewChat: Bool
    /// The tab showing: a page tab's column wears the page's own symbol.
    let tab: V2Tab

    private var symbol: String {
        if offersNewChat { return V2Tab.chats.symbol }
        return tab.isPage ? tab.symbol : V2Tab.bots.symbol
    }

    var body: some View {
        ZStack {
            V2Backdrop(drifts: false)
            VStack(spacing: 18) {
                Image(systemName: symbol)
                    .font(.system(size: 44, weight: .regular))
                    .foregroundStyle(.conduitTertiary)
                    .accessibilityHidden(true)
                if offersNewChat {
                    Button {
                        Haptics.medium()
                        // Chats narrowed to another dashboard's profile: its
                        // new chat, as the Chats bar's New Chat makes it.
                        if let focus = appState.chatsFarProfileInEffect {
                            appState.startNewChatInFarProfile(focus)
                        } else {
                            appState.startNewChat()
                        }
                    } label: {
                        Label(AppLocalization.string("Start a new conversation"), systemImage: "square.and.pencil")
                            .scaledFont(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.conduitAccent)
                    .conduitGlassControl(cornerRadius: 22, tint: .conduitAccent.opacity(0.12))
                    .disabled(!appState.canTapNewChat)
                }
            }
            .padding(24)
        }
        // Bots' has nothing to act on.
        .accessibilityHidden(!offersNewChat)
    }
}

// MARK: - Notice

/// A short notice over the top of the screen, with its own symbol: a pin
/// change that stayed on this iPhone and what Hermes said, a widget action
/// that couldn't finish, or a tap a call kept from switching (over the
/// call's screen too, RootView). It goes away after a few seconds, or on a
/// tap.
struct V2NoticeBanner: View {
    let notice: PinSyncNotice
    let dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: notice.systemImage)
                    .scaledFont(.footnote.weight(.semibold))
                    .foregroundStyle(Color.conduitAccent)
                    .accessibilityHidden(true)
                Text(notice.message)
                    .scaledFont(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .conduitGlassControl(cornerRadius: 20, interactive: false)
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityHint(Text(AppLocalization.string("Dismiss")))
        .task(id: notice.id) {
            do {
                try await Task.sleep(for: .seconds(6))
            } catch {
                return
            }
            dismiss()
        }
    }
}

// MARK: - Capsule tab bar

/// The tab bar: the tabs in a glass capsule, in the user's order
/// (`V2TabLayout.bar`), the selection highlight sliding between them on the
/// overshoot spring.
private struct V2CapsuleTabBar: View {
    @Binding var selection: V2Tab
    let tabs: [V2Tab]
    /// Tabs with something unseen (Pulse's new cards).
    var dotted: Set<V2Tab> = []
    /// Bots', Sessions' and Tasks' dots.
    @ObservedObject var marks: TabMarksStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var highlight

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                let isSelected = selection == tab
                let mark = TabMark.shown(on: tab, marks: marks.marks, dotted: dotted, bar: tabs)
                Button {
                    withAnimation(ConduitMotion.overshoot(reduceMotion: reduceMotion)) {
                        selection = tab
                    }
                } label: {
                    V2TabGlyph(tab: tab, size: 19, weight: .semibold)
                        .overlay(alignment: .topTrailing) { V2TabDot(mark: mark) }
                        .foregroundStyle(isSelected ? Color.conduitAccent : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(Color.primary.opacity(0.08))
                                    .matchedGeometryEffect(id: "selection", in: highlight)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(tab.title)
                .accessibilityValue(mark?.spoken ?? "")
                .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
                .accessibilityShowsLargeContentViewer {
                    if let assetName = tab.customImageName {
                        Label(tab.title, image: assetName)
                    } else {
                        Label(tab.title, systemImage: tab.symbol)
                    }
                }
                .macTooltip(tab.title)
            }
        }
        .padding(4)
        .conduitGlassControl(cornerRadius: 28, interactive: false)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }
}

/// Reads what the tabs' dots need while Conduit is on screen; coming back
/// to it, a new connection or another dashboard reads at once.
private struct TabMarksPoll: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    let connection: String
    let selected: V2Tab

    func body(content: Content) -> some View {
        // A hidden tab something opened stands in the bar while it shows.
        let restored = V2TabLayoutStore.shared.layout.shown.contains(selected) ? nil : selected
        content.task(id: "\(connection)|\(scenePhase == .active)|\(restored?.rawValue ?? "")") {
            guard scenePhase == .active else { return }
            await appState.runTabMarksPoll { $0 == restored || V2TabLayoutStore.shared.layout.shown.contains($0) }
        }
    }
}

/// The dot on a tab, at its icon's corner: gold for something unseen, the
/// larger amber one of a wait for what needs the user.
private struct V2TabDot: View {
    let mark: TabMark?

    var body: some View {
        switch mark {
        case .unread:
            Circle()
                .fill(Color.conduitAccent)
                .frame(width: 7, height: 7)
                .offset(x: 5, y: -3)
                .accessibilityHidden(true)
        case .needsYou:
            NeedsYouDot()
                .offset(x: 6, y: -4)
                .accessibilityHidden(true)
        case nil:
            EmptyView()
        }
    }
}

/// An iPhone Duo's side status strip: the clock, wifi and battery stand in
/// a column along one side of the window instead of across its top, and
/// the rest of that column is empty. The window's safe area shows it: a
/// wide inset on one side and none on the other. A landscape iPhone's
/// sensor gives both sides an inset, and an iPad or Mac window none, so
/// they keep the floating bar.
struct V2StatusStrip: Equatable {
    /// Narrower than this, a side inset is a sensor's or a corner's, not a
    /// strip with room for the tabs. The Duo's is 84 pt.
    static let minimumWidth: CGFloat = 72

    let edge: HorizontalEdge
    let width: CGFloat

    init?(insets: EdgeInsets, isPhone: Bool) {
        guard isPhone else { return nil }
        if insets.trailing >= Self.minimumWidth, insets.leading < 1 {
            edge = .trailing
            width = insets.trailing
        } else if insets.leading >= Self.minimumWidth, insets.trailing < 1 {
            edge = .leading
            width = insets.leading
        } else {
            return nil
        }
    }

    /// The column iOS's own controls stand in, down the strip: its window
    /// controls (a close and arrange capsule, a "…" circle) are 50 pt wide,
    /// 24 pt in from the screen's edge, on a Duo (issue 2118, a tester's
    /// screenshots). The tabs and the main button take the same column, so
    /// they line up under them at the same width.
    static let columnWidth: CGFloat = 50
    static let columnOuterMargin: CGFloat = 24

    /// The column's width, narrower in a strip without the room for it.
    var columnWidth: CGFloat { min(Self.columnWidth, width - 8) }

    /// The column's margin from the screen's edge, so it's centered where
    /// iOS's controls are: a little in from the strip's middle.
    var columnOuterMargin: CGFloat { max(4, min(Self.columnOuterMargin, width - columnWidth - 4)) }

    /// The most toolbar buttons a page standing as its tab's root keeps.
    /// iOS stands them down the strip from under the clock, and the tabs
    /// stay at its foot beside a tab's root: on the outer screen Pulse's
    /// four ran down under the tab bar (issue 4680). Two clear it, as the
    /// Inbox's and Artifacts' do.
    static let pageToolbarLimit = 2

    /// A page's toolbar buttons share the strip with the tabs: the window
    /// has a strip on the trailing side, where its trailing buttons stand
    /// (a leading strip leaves them their own corner), on one column, and
    /// nothing is pushed over the tab's root (pushed over it, the page
    /// hides the tabs and keeps all its buttons). Beside the list, on the
    /// inner screen, the column's bar isn't the strip.
    static func pageToolbarFolds(trailingStrip: Bool, isSplit: Bool, isRootCovered: Bool) -> Bool {
        trailingStrip && !isSplit && !isRootCovered
    }
}

/// The tab bar standing in a Duo's status strip: the same items as
/// the capsule, one above another, the selection sliding between them.
/// Icons only, as iOS's own controls in the strip: a title doesn't fit
/// their 50 pt column ("Settings" alone is 44 pt), and the labelled bar
/// was tall enough to run into those controls (issue 2118).
private struct V2StripTabBar: View {
    @Binding var selection: V2Tab
    let tabs: [V2Tab]
    var dotted: Set<V2Tab> = []
    /// Bots', Sessions' and Tasks' dots.
    @ObservedObject var marks: TabMarksStore
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var highlight

    var body: some View {
        VStack(spacing: 2) {
            ForEach(tabs) { tab in
                let isSelected = selection == tab
                let mark = TabMark.shown(on: tab, marks: marks.marks, dotted: dotted, bar: tabs)
                Button {
                    withAnimation(ConduitMotion.overshoot(reduceMotion: reduceMotion)) {
                        selection = tab
                    }
                } label: {
                    V2TabGlyph(tab: tab, size: 18, weight: .semibold)
                        .overlay(alignment: .topTrailing) { V2TabDot(mark: mark) }
                        .foregroundStyle(isSelected ? Color.conduitAccent : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background {
                            if isSelected {
                                Capsule(style: .continuous)
                                    .fill(Color.primary.opacity(0.08))
                                    .matchedGeometryEffect(id: "selection", in: highlight)
                            }
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(tab.title)
                .accessibilityValue(mark?.spoken ?? "")
                .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
                // The titles don't fit the controls' column: a long press
                // shows the tab's name, as at large Text Sizes.
                .accessibilityShowsLargeContentViewer {
                    if let assetName = tab.customImageName {
                        Label(tab.title, image: assetName)
                    } else {
                        Label(tab.title, systemImage: tab.symbol)
                    }
                }
            }
        }
        .padding(3)
        .frame(width: width)
        .conduitGlassControl(cornerRadius: width / 2, interactive: false)
    }
}

/// The chat a launch opens on (#1559). A window keeps where its chat was
/// showing (the tab, the pages under the chat, a group room) as
/// SceneStorage, which iOS restores when it ended Conduit in the background
/// and drops when the user swiped Conduit away: so a return after iOS
/// closed Conduit comes back to the chat, and a launch the user chose
/// still opens on Chats (Eric, 2026-10-15 and 2026-10-31). The chat is the
/// one Conduit resumes, by "When returning to Conduit"; a room opens again
/// once Hermes is connected.
struct V2ReopenedConversation: Codable, Equatable {
    static let sceneStorageKey = "conduit.v2.conversationOnLeave"

    /// "chats" or "bots", or "pulse" or "artifacts" where the page is a tab.
    var tab: String
    /// The pages under the chat in that tab, bottom first: "project:<id>",
    /// "pulse", "artifacts".
    var under: [String] = []
    /// The group room showing, in place of the tab's chat.
    var roomID: String?

    /// Where a launch opens: the tab, its path, and a room to open once
    /// Hermes is connected (its screen is pushed as it opens).
    struct Launch: Equatable {
        var tab: V2Tab
        var path: [V2Route]
        var roomID: String?

        /// The tab is still as the launch left it: no tap took the reader
        /// elsewhere, and no room opened another way.
        func isUntouched(tab shown: V2Tab, path shownPath: [V2Route], roomOpen: Bool) -> Bool {
            shown == tab && shownPath == path && !roomOpen
        }

        /// What a launch's room does next: open it while the tab is
        /// untouched and Hermes lists it; give up once the reader went
        /// elsewhere, or Hermes' list has no such room (or it's disbanded);
        /// otherwise ask Hermes for its rooms first.
        func roomStep(in rooms: [GroupRoom], listed: Bool, tab shown: V2Tab, path shownPath: [V2Route], roomOpen: Bool) -> RoomStep {
            guard let roomID, isUntouched(tab: shown, path: shownPath, roomOpen: roomOpen) else { return .giveUp }
            if let room = rooms.first(where: { $0.roomID == roomID }) {
                return room.isDisbanded ? .giveUp : .open(room)
            }
            return listed ? .giveUp : .askHermes
        }
    }

    enum RoomStep: Equatable {
        case open(GroupRoom)
        case askHermes
        case giveUp
    }

    /// What the window keeps: where the showing chat or room is, or
    /// nothing while no chat shows.
    static func record(showing tab: V2Tab?, path: [V2Route], roomID: String?) -> String {
        kept(showing: tab, path: path, roomID: roomID)?.encoded ?? ""
    }

    /// The record itself, compared on each render and only encoded when it
    /// changes.
    static func kept(showing tab: V2Tab?, path: [V2Route], roomID: String?) -> V2ReopenedConversation? {
        guard let tab, V2Tab.chatTabs.contains(tab), path.last == .conversation else { return nil }
        let under = path.dropLast().compactMap { route -> String? in
            switch route {
            case .project(let project): return "project:" + project.id
            case .pulse: return "pulse"
            case .artifacts: return "artifacts"
            case .inbox: return "inbox"
            // No chat opens from Live Pages, so none is ever kept over it.
            case .conversation, .pages: return nil
            }
        }
        return V2ReopenedConversation(tab: tab.rawValue, under: under, roomID: roomID)
    }

    /// What the window's SceneStorage holds.
    var encoded: String {
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Where this launch opens, when there's a chat to open: Bots needs the
    /// kept chat to be a Bot Chat, Chats any kept chat or a saved copy on
    /// screen, a room only its id. A page under the chat comes back while
    /// it's still there (a project this profile lists, Pulse while it
    /// shows); one that isn't is left out. A launch that opens a new chat
    /// shows it in Chats, whichever chat it was, and with no page under it.
    static func launch(
        stored: String,
        lastChat: SessionReference.Kind?,
        hasSavedCopy: Bool,
        projects: [ProjectSummary],
        showsPulse: Bool,
        showsInbox: Bool = false,
        opensNewChat: Bool = false
    ) -> Launch? {
        guard !stored.isEmpty,
              let kept = try? JSONDecoder().decode(V2ReopenedConversation.self, from: Data(stored.utf8)),
              let tab = V2Tab(rawValue: kept.tab) else { return nil }
        let under: [V2Route] = kept.under.compactMap { token in
            switch token {
            case "pulse": return showsPulse ? .pulse : nil
            case "artifacts": return .artifacts
            case "inbox": return showsInbox ? .inbox : nil
            default:
                guard token.hasPrefix("project:") else { return nil }
                let id = String(token.dropFirst("project:".count))
                return projects.first { $0.id == id }.map(V2Route.project)
            }
        }
        if let roomID = kept.roomID, !roomID.isEmpty {
            // A room saved on a tab this dashboard doesn't have comes back on
            // Chats, a conversation tab, rather than on the missing tab.
            let roomTab: V2Tab = (tab == .inbox && !showsInbox) ? .chats : tab
            return Launch(tab: roomTab, path: under, roomID: roomID)
        }
        if opensNewChat { return Launch(tab: .chats, path: [.conversation]) }
        switch tab {
        case .bots:
            guard lastChat == .bot else { return nil }
        case .chats, .artifacts, .places:
            guard lastChat != nil || hasSavedCopy else { return nil }
        case .pulse:
            // The tab itself is gone where the dashboard has no Pulse.
            guard showsPulse, lastChat != nil || hasSavedCopy else { return nil }
        case .inbox:
            // Gone on this server: the chat it opened comes back on Chats,
            // which still shows conversations, rather than being dropped.
            guard lastChat != nil || hasSavedCopy else { return nil }
            return Launch(tab: showsInbox ? .inbox : .chats, path: under + [.conversation])
        case .tasks, .settings, .pages, .studio, .code, .pinnedBot:
            return nil
        }
        return Launch(tab: tab, path: under + [.conversation])
    }
}

/// Pure layout decisions for the floating tab bar, voice button and bottom
/// clearance when `V2Tab.pinnedBot` is selected.
enum V2PinnedBotBarLayout {
    /// Whether the floating capsule tab bar is visible at the bottom of the shell.
    static func showsFloatingTabBar(
        hasStatusStrip: Bool,
        selectedTab: V2Tab,
        split: Bool,
        listSetAside: Bool,
        conversationVisible: Bool,
        pulseVisible: Bool,
        pinnedBotShowsChat: Bool,
        pinnedComposerActive: Bool
    ) -> Bool {
        guard !hasStatusStrip else { return false }
        if selectedTab == .pinnedBot {
            return !pinnedBotShowsChat || !pinnedComposerActive
        }
        return (split && !listSetAside) || (!conversationVisible && !pulseVisible)
    }

    /// Whether the active chat already shows its own round voice button beside
    /// the composer, so the shell's floating voice button steps aside to avoid
    /// two stacked voice buttons.
    static func hasChatVoiceBeside(
        selectedTab: V2Tab,
        split: Bool,
        path: [V2Route],
        inRoom: Bool,
        pinnedBotShowsChat: Bool,
        roundButtonBeside: Bool
    ) -> Bool {
        if selectedTab == .pinnedBot {
            return pinnedBotShowsChat && !inRoom && roundButtonBeside
        }
        return V2SplitLayout.hasChatVoiceBeside(split: split, path: path, inRoom: inRoom)
    }

    /// Bottom clearance applied to `V2Tab.pinnedBot` while the floating tab bar
    /// is visible: lifts the resting composer and round voice button above the
    /// bar, and keeps deleted/error/loading states centered above it too.
    static func pinnedConversationClearance(
        tabBarHeight: CGFloat,
        hasStatusStrip: Bool,
        pinnedBotShowsChat: Bool,
        pinnedComposerActive: Bool
    ) -> CGFloat {
        guard !hasStatusStrip else { return 0 }
        guard !pinnedBotShowsChat || !pinnedComposerActive else { return 0 }
        return tabBarHeight
    }
}

/// The switch between V2's tab shell and the drawer shell it replaces.
enum V2ShellPreference {
    static let key = "conduit.useV2Shell"
    static let defaultValue = true

    /// The same value the views read through `@AppStorage`.
    static var isOn: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? defaultValue
    }
}

/// Whether the gold button beside the tabs starts a new chat instead of
/// voice, for people who'd rather not talk. Voice then moves to the top
/// bar's New chat slot; a chat's own voice button stays.
enum V2MainButtonPreference {
    static let key = "conduit.v2.mainButtonNewChat"
    static let defaultValue = false
}

/// Whether a wide window shows the Chats or Bots list beside the open chat
/// (#1164). Off, the chat takes the whole window, as on a phone. Kept on
/// this device only: it depends on the screen, so it isn't synced.
enum V2ChatListPreference {
    static let key = "conduit.v2.chatListBeside"
    static let defaultValue = true
}

private struct V2TabBarClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// The floating tab bar's height, for a tab whose own NavigationStack
    /// gives each of its screens the clearance; 0 outside the V2 shell.
    var v2TabBarClearance: CGFloat {
        get { self[V2TabBarClearanceKey.self] }
        set { self[V2TabBarClearanceKey.self] = newValue }
    }
}

extension View {
    /// Room under the V2 floating tab bar, set inside a tab's own
    /// NavigationStack on each screen it shows, as the shell's
    /// `tabBarClearance` does for the other tabs. Nothing outside V2.
    /// Each such screen also takes the window's side safe area
    /// (`windowSideContent`, #1900): Settings' pages pushed by a link
    /// (Diagnostics, a provider, a skill) come only through here.
    func v2TabBarClearance() -> some View {
        modifier(V2TabBarClearance())
            .windowSideContent()
    }
}

extension View {
    /// A page's search field, under its title and always shown. iOS 26 puts
    /// a pushed page's search at the foot of an iPhone screen, behind the
    /// floating tab bar and the main button, where it can't be seen or
    /// tapped, and in a Duo's status strip over the tabs. Every page that
    /// can show with the tabs up (Settings' pages, Artifacts, the Model
    /// page) searches here instead; a sheet, with no tabs over it, keeps
    /// iOS's own place (`scripts/tests/test_page_search_source_contract.py`).
    func pageSearchable(text: Binding<String>, prompt: Text) -> some View {
        searchable(text: text, placement: .navigationBarDrawer(displayMode: .always), prompt: prompt)
    }
}

private struct V2TabBarClearance: ViewModifier {
    @Environment(\.v2TabBarClearance) private var height

    @ViewBuilder
    func body(content: Content) -> some View {
        if height > 0 {
            content.v2EdgeBar(.bottom) {
                Color.clear
                    .frame(height: height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        } else {
            content
        }
    }
}

