//
//  TranscriptView.swift
//  Conduit
//
//  The chat transcript drawn by a collection view (#1533, the transcript
//  rewrite).
//

import SwiftUI
import UIKit

/// The chat's transcript (#1533, the transcript rewrite): a collection view
/// laid out by TranscriptLayout, its offset TranscriptScroller's alone. The
/// rows are TranscriptModel's, each drawn by ChatView's SwiftUI in a hosting
/// controller of its own (TranscriptCell), with the chat's environment
/// handed to it (TranscriptCellEnvironment). A group room's transcript is
/// one too, its rows GroupRoomTranscript's, drawn by GroupChatView.
///
/// It fills the area around it, under the bars at its edges and the
/// keyboard, and keeps its rows clear of them with content insets: `insets`
/// is the safe area there (the header, the pinned replies, the composer, the
/// keyboard, a readable column's margins). A change SwiftUI animates (the
/// keyboard coming up, a bar growing) moves the insets, and the scroller's
/// offset with them, in the same animation.
struct TranscriptView: UIViewControllerRepresentable {
    let appState: AppState
    let scroller: TranscriptScroller
    let rows: [TranscriptRow]
    /// Draws a row (ChatView's, or a group room's GroupChatView's).
    let rowContent: @MainActor (TranscriptRow) -> AnyView
    /// The rows' opened and closed runs (ChatRowDisclosure), one per chat or
    /// room.
    let disclosure: ChatRowDisclosure
    let insets: EdgeInsets
    /// The conversation drawn: measured heights are kept per conversation,
    /// whose row ids can repeat another's.
    let conversation: String
    /// The composer floats over the transcript (V2), which scrolls on under
    /// it and its header with the soft edge.
    let composerFloats: Bool
    /// The scope the rows drawn are (TranscriptScroller.renderedScrollScope),
    /// told to `layoutSettled` once a pass has laid them out. A group room
    /// has none.
    var renderedScope: ChatRenderedScrollScope? = nil
    var layoutSettled: @MainActor (ChatRenderedScrollScope) -> Void = { _ in }
    /// The composer ⌘V in the transcript pastes into, on a Mac (issue
    /// 1692): the chat's or the room's.
    var pasteTarget: ComposerPasteTarget? = nil
    /// The slide a Bot Chat and its workstream change places with, on a
    /// screen that shows both (`TranscriptSwapMotion`).
    var swapMotion: TranscriptSwapMotion? = nil
    /// The rows wait unbuilt: a Bot Chat's cover hides the chat open
    /// before, which the coming chat replaces (`AppState.botChatCoverBot`).
    var holdsRows = false
    /// The Bot Chat cover over this transcript, told once a chat's own rows
    /// are laid out.
    var coverFade: BotChatCoverFade? = nil
    /// Plays a message sent from here out of the composer
    /// (`SentBubbleDrip`).
    var sentDrip: SentBubbleDrip? = nil

    func makeUIViewController(context: Context) -> TranscriptViewController {
        TranscriptViewController(appState: appState, scroller: scroller)
    }

    func updateUIViewController(_ controller: TranscriptViewController, context: Context) {
        controller.rowContent = rowContent
        controller.layoutSettled = layoutSettled
        controller.pasteTarget = pasteTarget
        controller.swapMotion = swapMotion
        controller.coverFade = coverFade
        controller.sentDrip = sentDrip
        let transaction = context.transaction
        controller.update(
            rows: rows,
            environment: TranscriptCellEnvironment(context.environment, disclosure: disclosure),
            insets: insets,
            insetsAnimation: transaction.disablesAnimations ? nil : transaction.animation,
            conversation: conversation,
            composerFloats: composerFloats,
            renderedScope: renderedScope,
            holdsRows: holdsRows
        )
    }

    static func dismantleUIViewController(_ controller: TranscriptViewController, coordinator: ()) {
        controller.detach()
    }
}

/// Holds the transcript's collection view, its rows' hosting controllers
/// (children of this one, so what a row presents, a sheet or a popover,
/// has a place to present from) and the scroller's attachment to them.
@MainActor
final class TranscriptViewController: UIViewController, UICollectionViewDelegate, UIGestureRecognizerDelegate, TranscriptSwapStage, SentBubbleDripStage {
    let layout = TranscriptLayout()
    private(set) lazy var collectionView = TranscriptCollectionView(frame: .zero, collectionViewLayout: layout)
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>?
    let scroller: TranscriptScroller
    private let appState: AppState
    /// What the rows read of the chat's environment. A change reaches the
    /// rows drawn in place, their content as it is (TranscriptCell's
    /// updateEnvironment), never by publishing during SwiftUI's update.
    private var rowEnvironment = TranscriptCellEnvironment(EnvironmentValues(), disclosure: nil)
    var rowContent: @MainActor (TranscriptRow) -> AnyView = { _ in AnyView(EmptyView()) }
    var layoutSettled: @MainActor (ChatRenderedScrollScope) -> Void = { _ in }
    weak var coverFade: BotChatCoverFade?
    /// Slides this transcript when its chat is swapped in place.
    var swapMotion: TranscriptSwapMotion? {
        didSet {
            guard swapMotion !== oldValue else { return }
            if oldValue?.stage === self { oldValue?.stage = nil }
            swapMotion?.stage = self
        }
    }
    /// Tells this transcript of a message sent from here.
    var sentDrip: SentBubbleDrip? {
        didSet {
            guard sentDrip !== oldValue else { return }
            if oldValue?.stage === self { oldValue?.stage = nil }
            sentDrip?.stage = self
        }
    }
    let dripPlayer = SentBubbleDripPlayer()
    private(set) var conversationJustChanged = false
    /// The rows slid away and wait for `slideIn` or `comeBack`. Kept here
    /// rather than read off the layer: UIKit drops a layer's animations
    /// when the app leaves the screen, and the rows must still come back.
    private(set) var rowsAreAway = false

    private var rowsByID: [String: TranscriptRow] = [:]
    private var appliedRows: [TranscriptRow] = []
    private var appliedConversation: String?
    /// The conversation the rows in the cells are, whose kept heights the
    /// layout goes by: rows carried over from the chat left keep theirs.
    private var rowsConversation: String?
    /// The conversation whose own rows were drawn, and are to be told
    /// laid out (`ownRowsLaidOut`) after the next pass, or were.
    private var ownRowsToReport: String?
    private var ownRowsReported: String?
    private var hasAppliedRows = false
    private var attached = false
    private var lastOffsetY: CGFloat = 0
    /// What the last pass the scroller heard of had: a pass with the same
    /// is a scroll's, which the scroller hears of through the offset.
    private var seenLayout: (generation: UInt64, size: CGSize, insets: UIEdgeInsets)?
    private var tracedContentHeight: CGFloat = 0
    private var pendingScope: ChatRenderedScrollScope?
    private var reportedScope: ChatRenderedScrollScope?
    /// Hosting controllers taken out of their cells while something was
    /// presented: a row's sheet or popover lives as long as its hosting
    /// controller shows that row, so a cell reused meanwhile gets a new one
    /// and the old one waits here, hidden, until nothing is presented.
    private var parked: [UIHostingController<TranscriptCellRoot>] = []
    private let parkingView = UIView()
    /// A pass is asked for after a row resized on its own (`rowResized`).
    private var passAsked = false

    init(appState: AppState, scroller: TranscriptScroller) {
        self.scroller = scroller
        self.appState = appState
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let view = UIView()
        view.backgroundColor = .clear
        collectionView.frame = view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(collectionView)
        parkingView.isHidden = true
        parkingView.isUserInteractionEnabled = false
        view.addSubview(parkingView)
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.backgroundColor = .clear
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.automaticallyAdjustsScrollIndicatorInsets = false
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .interactive
        collectionView.allowsSelection = false
        collectionView.delegate = self
        collectionView.register(TranscriptCell.self, forCellWithReuseIdentifier: TranscriptCell.reuseIdentifier)
        collectionView.didLayout = { [weak self] in self?.collectionViewDidLayout() }
        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { [weak self] collectionView, indexPath, id in
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: TranscriptCell.reuseIdentifier, for: indexPath)
            if let cell = cell as? TranscriptCell {
                if cell.knowsHeight == nil {
                    cell.knowsHeight = { [weak self] id, width in
                        self?.layout.hasCurrentMeasurement(of: id, width: width) ?? false
                    }
                }
                self?.configure(cell, id: id)
            }
            return cell
        }
        // After UIScrollView's own target, so a fling has begun by the time
        // the scroller hears the finger lift.
        collectionView.panGestureRecognizer.addTarget(self, action: #selector(handlePan(_:)))
        // A tap between rows or beside them puts the keyboard away, as one
        // on a row does (TranscriptCellRoot).
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        collectionView.addGestureRecognizer(tap)
        // On a Mac a click anywhere in the transcript, on a row too, leaves
        // it the keys, so ⌘V pastes into the composer (issue 1692).
        if ComposerLayout.transcriptTakesPaste() {
            let pasteTap = UITapGestureRecognizer(target: self, action: #selector(takeKeysAfterClick))
            pasteTap.cancelsTouchesInView = false
            pasteTap.delegate = self
            collectionView.addGestureRecognizer(pasteTap)
            self.pasteTap = pasteTap
        }
    }

    /// Saves a chat trace when rows on screen aren't drawn (issue 1942).
    private lazy var blankWatch = TranscriptBlankWatch(controller: self)

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        blankWatch.start()
        dropParkedIfIdle()
        // Fingers on the transcript and the swipe back over it, in the
        // recorder (issue 1687).
        TranscriptTouchTrace.watch(collectionView, navigationController: navigationController)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        blankWatch.stop()
    }

    func detach() {
        blankWatch.stop()
        dripPlayer.stop()
        scroller.detach(collectionView)
        TranscriptTouchTrace.unwatch(collectionView)
        attached = false
    }

    // MARK: - Updates

    func update(
        rows: [TranscriptRow],
        environment: TranscriptCellEnvironment,
        insets: EdgeInsets,
        insetsAnimation: Animation?,
        conversation: String,
        composerFloats: Bool,
        renderedScope: ChatRenderedScrollScope?,
        holdsRows: Bool = false
    ) {
        // The rows need the data source viewDidLoad makes.
        loadViewIfNeeded()
        // A presentation that closed since leaves nothing to keep aside for.
        dropParkedIfIdle()
        // Before the rows: a cell configured for them draws with these.
        if environment != rowEnvironment {
            // Rows measured under the last environment, off screen too,
            // measure again as their cells next show them, unless only
            // something no row's height reads changed.
            // Most changes in a live chat name their rows (a turn starting
            // or ending, a reply landing): only those measure again, so
            // scrolling back after a turn keeps the rest (issue 2358).
            if let ids = environment.measurementChange(from: rowEnvironment).rowIDs(in: rows) {
                layout.forgetMeasurements(of: ids)
            } else {
                layout.forgetCurrentMeasurements()
            }
            rowEnvironment = environment
            for case let cell as TranscriptCell in collectionView.visibleCells {
                cell.updateEnvironment(environment)
            }
            for hosting in parked {
                hosting.rootView.rowEnvironment = environment
            }
        }
        applyInsets(insets, animation: insetsAnimation)
        applyEdgeEffect(composerFloats: composerFloats)
        appliedConversation = conversation
        let pass = rowsPass.update(rows: rows, conversation: conversation, holds: holdsRows)
        // Under a Bot Chat's cover nothing is built: the chat open before
        // isn't shown, and the coming chat's rows follow.
        if pass.action == .hold { return }
        if pass.conversationChanged {
            ownRowsReported = nil
            ownRowsToReport = nil
            dripPlayer.stop()
            sentDrip?.forget()
        }
        if case .apply(let redrawingAll) = pass.action {
            rowsConversation = conversation
            layout.setScope("\(conversation)|\(environment.textScope)")
            applyRows(rows, redrawingAll: redrawingAll)
            if ownRowsReported != conversation {
                ownRowsToReport = conversation
                collectionView.setNeedsLayout()
            }
        } else if let rowsConversation {
            layout.setScope("\(rowsConversation)|\(environment.textScope)")
        }
        showsRowsOfChatLeft = rowsPass.showsRowsOfChatLeft
        rowsWereDrawn(conversationChanged: pass.conversationChanged)
        if renderedScope != pendingScope {
            pendingScope = renderedScope
            collectionView.setNeedsLayout()
        }
    }

    // MARK: - A sent message's drip (SentBubbleDrip)

    /// When a message waiting for its chat to open was last among the rows.
    private var waitingRowDrawn: CFTimeInterval = -.infinity
    private static let waitingRowGrace: CFTimeInterval = 1

    /// The message sent from here leaves the composer: now, if its row is
    /// drawn, or with the pass that draws it.
    func drip(row: String) {
        guard attached, let index = appliedRows.firstIndex(where: { $0.id == row }) else { return }
        // Not a chat sliding in or under its cover, nor a row under a finger.
        // A message that waited for its chat to open was drawn already,
        // waiting: the row that takes its place stays put.
        guard !rowsAreAway, !collectionView.isTracking, view.window != nil,
              CACurrentMediaTime() - waitingRowDrawn > Self.waitingRowGrace else {
            sentDrip?.played(row: row)
            return
        }
        guard let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? TranscriptCell,
              cell.hostedRowID == row else { return }
        sentDrip?.played(row: row)
        dripPlayer.play(
            cell: cell,
            origin: sentDrip?.origin,
            in: view,
            floor: collectionView.frame.maxY - collectionView.adjustedContentInset.bottom,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
    }

    // MARK: - Swap slide (TranscriptSwapMotion)

    /// The rows as the chat changed, until the new chat's replace them.
    private var rowsPass = TranscriptRowsPass()
    private var showsRowsOfChatLeft = false
    var showsChatRows: Bool { !showsRowsOfChatLeft && appliedRows.contains(where: \.isChatRow) }
    var shownConversation: String? { appliedConversation }

    /// Rows were applied. Another chat's slide in when the screen swapped
    /// them for the last one's, in the commit that draws them: its own
    /// rows, so a chat still waiting for them (its welcome showing) slides
    /// in when they land. Any other chat just shows.
    private func rowsWereDrawn(conversationChanged: Bool) {
        if conversationChanged, let swapMotion, swapMotion.waitsForAnotherChat(than: appliedConversation) {
            // Another chat's rows than the swap waiting was asked for (a
            // quick second swap the screen hears of after this pass, issue
            // 2513): they don't come in with the first swap's slide. The
            // screen asks theirs before this pass ends; asked for nothing
            // (the same chat drawn under its open id), the waiting swap
            // brings them in as before.
            conversationJustChanged = true
            let drawn = appliedConversation
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.conversationJustChanged = false
                guard self.appliedConversation == drawn, let motion = self.swapMotion,
                      motion.waitsForAnotherChat(than: drawn) else { return }
                if let swap = motion.rowsDrawn(conversationChanged: true, chatRows: self.showsChatRows) {
                    self.slideIn(swap)
                }
            }
            return
        }
        guard let swapMotion, swapMotion.expected != nil else {
            guard conversationChanged else { return }
            // The screen may hear of the open after the transcript: until
            // this pass ends, it can still ask for the chat's slide. Asked
            // for nothing, the chat just shows, and rows that left for it
            // come back.
            conversationJustChanged = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.conversationJustChanged = false
                if self.swapMotion?.expected == nil { self.comeBack() }
            }
            return
        }
        if let swap = swapMotion.rowsDrawn(conversationChanged: conversationChanged, chatRows: showsChatRows) {
            slideIn(swap)
        }
    }

    /// Toward the trailing edge, in points.
    private func swapDistance(_ widths: CGFloat) -> CGFloat {
        let trailing: CGFloat = collectionView.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        return widths * trailing * collectionView.bounds.width
    }

    /// A picture of the rows that left, which slides out in their place:
    /// the open replaces the rows themselves within a few milliseconds
    /// (with the new chat's welcome first, often), and those would slide
    /// out instead. The rows wait unseen until `slideIn` or `comeBack`.
    private(set) var leaving: UIView?

    func slideOut(_ swap: BotChatSwap, atOnce: Bool) {
        guard isViewLoaded else { return }
        let layer = collectionView.layer
        let distance = swapDistance(TranscriptSwapSlide.leavingShift(swap))
        if let picture = leaving ?? collectionView.snapshotView(afterScreenUpdates: false) {
            // From where the rows show now (a slide in still playing), or
            // where the picture already is (asked again while away).
            let out = TranscriptSwapSlide.out(from: leaving == nil ? layer : picture.layer, by: distance)
            if leaving == nil {
                picture.frame = collectionView.frame
                picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                picture.isUserInteractionEnabled = false
                picture.accessibilityElementsHidden = true
                view.insertSubview(picture, aboveSubview: collectionView)
                leaving = picture
            }
            picture.layer.add(out, forKey: TranscriptSwapSlide.key)
            layer.add(TranscriptSwapSlide.unseen(), forKey: TranscriptSwapSlide.key)
        } else {
            layer.add(TranscriptSwapSlide.out(from: layer, by: distance), forKey: TranscriptSwapSlide.key)
        }
        // Away, the rows take no taps where they were: only what shows
        // moved, not the views.
        rowsAreAway = true
        collectionView.isUserInteractionEnabled = false
        collectionView.accessibilityElementsHidden = true
        // Sent to the render server now, so it plays while the open that
        // follows keeps the main thread.
        if atOnce { CATransaction.flush() }
    }

    func slideIn(_ swap: BotChatSwap) {
        guard isViewLoaded else { return }
        rowsAreBack()
        let slide = TranscriptSwapSlide.in(
            from: swapDistance(TranscriptSwapSlide.arrivingShift(swap)),
            opacity: TranscriptSwapSlide.arrivingOpacity(swap)
        )
        collectionView.layer.add(slide, forKey: TranscriptSwapSlide.key)
    }

    func comeBack() {
        guard isViewLoaded else { return }
        let layer = collectionView.layer
        // Only rows that left and are held away: a slide in ends on its own.
        guard rowsAreAway else { return }
        // From where the picture of them went.
        layer.add(TranscriptSwapSlide.back(from: leaving?.layer ?? layer), forKey: TranscriptSwapSlide.key)
        leaving?.removeFromSuperview()
        leaving = nil
        rowsAreBack()
    }

    /// The rows show again, so they take taps and VoiceOver again. The
    /// picture of the ones that left finishes its slide (it ends unseen),
    /// then goes.
    private func rowsAreBack() {
        if let picture = leaving {
            leaving = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + TranscriptSwapSlide.outDuration) { [weak picture] in
                picture?.removeFromSuperview()
            }
        }
        rowsAreAway = false
        collectionView.isUserInteractionEnabled = true
        collectionView.accessibilityElementsHidden = false
    }

    /// The rows, by id: a row that changed draws again in its cell, the
    /// rest as they are. `redrawingAll` draws every row again (another
    /// conversation, whose rows can share ids with the last one's: Load
    /// earlier, the live rows).
    private func applyRows(_ rows: [TranscriptRow], redrawingAll: Bool) {
        // The model hands back the rows it holds while its input stays the
        // same, as on most of SwiftUI's updates: no row-by-row comparison.
        if hasAppliedRows, !redrawingAll, Self.sameStorage(rows, appliedRows) { return }
        let changes = TranscriptChangeSet.between(appliedRows, rows)
        guard let dataSource else { return }
        guard !changes.isEmpty || !hasAppliedRows || redrawingAll else {
            // Rows that draw the same (an input that changed none of them):
            // nothing to draw, but the next update holding them skips the
            // comparison.
            appliedRows = rows
            return
        }
        if appliedRows.contains(where: { $0.id == TranscriptRow.pendingSendID }) { waitingRowDrawn = CACurrentMediaTime() }
        let redrawn = redrawingAll ? rows.map(\.id).filter { rowsByID[$0] != nil } : changes.changed
        appliedRows = rows
        hasAppliedRows = true
        rowsByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        layout.setRows(rows, changed: redrawn + changes.inserted)
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(rows.map(\.id), toSection: 0)
        if !redrawn.isEmpty {
            snapshot.reconfigureItems(redrawn)
        }
        dataSource.apply(snapshot, animatingDifferences: false)
        // Diffable snapshot updates can apply layout and `contentSize` inside
        // `_endItemAnimationsWithInvalidationContext:` without triggering
        // `layoutSubviews()`; tell the scroller now so it places the offset in
        // the same frame (#3872).
        if attached {
            collectionViewDidLayout()
        }
        ResponsivenessSignposts.signposter.emitEvent(
            "Transcript rows",
            "\(rows.count, privacy: .public) rows, \(redrawn.count + changes.inserted.count, privacy: .public) drawn, all \(redrawingAll, privacy: .public)"
        )
    }

    /// The same array, not only equal rows: an array shares its storage
    /// until it's changed.
    private static func sameStorage(_ rows: [TranscriptRow], _ other: [TranscriptRow]) -> Bool {
        rows.count == other.count && rows.withUnsafeBufferPointer { new in
            other.withUnsafeBufferPointer { new.baseAddress == $0.baseAddress }
        }
    }

    /// The insets, in `animation` when SwiftUI animates their change: the
    /// pass inside it, where the scroller hears of them, moves the offset
    /// in the same animation (following, the end stays on the composer as
    /// the keyboard comes up).
    private func applyInsets(_ insets: EdgeInsets, animation: Animation?) {
        layout.setSideInsets(leading: insets.leading, trailing: insets.trailing)
        let content = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        guard collectionView.contentInset != content else { return }
        let collectionView = collectionView
        // A bar giving back height: the room under a sent message grows
        // for it, and is laid out, before UIKit takes the inset and pulls
        // an offset past the old end back to it (the jump after a send).
        // The raw inset is the adjusted one here: the collection view's
        // contentInsetAdjustmentBehavior is .never.
        if attached, scroller.bottomInsetWillShrink(to: content.bottom) {
            collectionView.layoutIfNeeded()
        }
        let scroller = scroller
        let change = {
            collectionView.contentInset = content
            collectionView.verticalScrollIndicatorInsets = content
        }
        defer { scroller.bottomInsetApplied() }
        guard let animation, attached else {
            change()
            collectionView.setNeedsLayout()
            return
        }
        let changeAndLayOut = {
            change()
            collectionView.layoutIfNeeded()
        }
        UIView.animate(animation, changes: changeAndLayOut)
    }

    /// iOS 26's soft edges, as the stack had them: under the header
    /// (V2SoftTopScrollEdge) and under the floating composer (v2EdgeBar's
    /// system bar; on a Mac its own fade stands in). Before iOS 26 the
    /// fades are masks over this view, as before.
    private func applyEdgeEffect(composerFloats: Bool) {
        guard #available(iOS 26.0, *) else { return }
        collectionView.topEdgeEffect.style = composerFloats ? .soft : .automatic
        collectionView.bottomEdgeEffect.style = composerFloats && V2SystemScrollEdge.isUsed ? .soft : .automatic
    }

    private func configure(_ cell: TranscriptCell, id: String) {
        guard let row = rowsByID[id] else { return }
        if cell.hostedRowID != id {
            dripPlayer.forget(cell)
            if presentedViewController != nil, let hosting = cell.releaseHosting() { park(hosting) }
        }
        let root = TranscriptCellRoot(
            rowID: id,
            content: rowContent(row),
            rowEnvironment: rowEnvironment,
            appState: appState,
            resized: { [weak self] size in self?.rowResized(id, to: size) }
        )
        cell.host(root, rowID: id, in: self)
    }

    /// A row changed height on its own (a reply's text revealed a few
    /// characters at a time, a picture loading). It finds out while UIKit
    /// lays out the row's cell, after the collection view's own pass, so
    /// the pass that lays the rows out again, and moves a following reader
    /// to the new end, is asked for at once: left to UIKit, it waits for
    /// whatever next wakes the main thread, with the row cut off at its
    /// cell's bottom and the reader a line short of the end meanwhile.
    private func rowResized(_ id: String, to size: CGSize) {
        layout.rowResized(id, to: size)
        guard !passAsked else { return }
        passAsked = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.passAsked = false
            // A transcript taken down since lays nothing out: its pass
            // would attach it to the scroller again.
            guard self.attached else { return }
            self.collectionView.layoutIfNeeded()
        }
    }

    /// A cell made ready off screen before the chat's environment changed
    /// takes the change as it comes on screen.
    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        (cell as? TranscriptCell)?.updateEnvironment(rowEnvironment)
    }

    // MARK: - Layout

    /// After every pass of the collection view's, scrolls included: the
    /// scroller hears of the passes that moved a row, the content's size,
    /// the viewport or the insets.
    private func collectionViewDidLayout() {
        guard collectionView.bounds.height > 0 else { return }
        let current = (layout.generation, collectionView.bounds.size, collectionView.adjustedContentInset)
        traceSurface(size: current.1, insets: current.2)
        if !attached {
            attached = true
            seenLayout = current
            lastOffsetY = collectionView.contentOffset.y
            ChatViewportWatch.shared.surfaceChanged()
            scroller.attach(collectionView)
        } else if let seen = seenLayout, seen != current {
            seenLayout = current
            if seen.size != current.1 { ChatViewportWatch.shared.surfaceChanged() }
            scroller.layoutChanged()
        } else if seenLayout == nil {
            seenLayout = current
        }
        dropParkedIfIdle()
        if let row = sentDrip?.sentRow { drip(row: row) }
        reportSettledScope()
        reportOwnRows()
    }

    /// A chat's own rows are laid out: a Bot Chat's cover over them lifts
    /// (`BotChatCoverFade`), on the next turn, outside this pass.
    private func reportOwnRows() {
        guard let conversation = ownRowsToReport else { return }
        ownRowsToReport = nil
        ownRowsReported = conversation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.appliedConversation == conversation else { return }
            self.coverFade?.ownRowsLaidOut()
        }
    }

    /// The recorder's lines for the collection view's size (a rotation, a
    /// split window), its insets (a bar, the keyboard) and its content's
    /// height.
    private func traceSurface(size: CGSize, insets: UIEdgeInsets) {
        if let seen = seenLayout {
            if seen.size != size {
                ChatViewportTrace.shared.log(String(
                    format: "surface bounds %.1fx%.1f -> %.1fx%.1f",
                    seen.size.width, seen.size.height, size.width, size.height
                ))
            }
            if seen.insets != insets {
                ChatViewportTrace.shared.log(String(format: "surface inset top %.1f bottom %.1f", insets.top, insets.bottom))
            }
        }
        let contentHeight = collectionView.contentSize.height
        if abs(contentHeight - tracedContentHeight) > 0.5 {
            ChatViewportTrace.shared.log(String(
                format: "surface contentSize h %.1f -> %.1f", tracedContentHeight, contentHeight
            ))
            tracedContentHeight = contentHeight
        }
    }

    /// The rows the scroller's scope names are laid out: AppState's
    /// handshake hears it on the next turn, outside this pass.
    private func reportSettledScope() {
        guard let scope = pendingScope, scope != reportedScope else { return }
        reportedScope = scope
        DispatchQueue.main.async { [weak self] in
            self?.layoutSettled(scope)
        }
    }

    // MARK: - Parked hosting controllers

    private func park(_ hosting: UIHostingController<TranscriptCellRoot>) {
        parkingView.addSubview(hosting.view)
        parked.append(hosting)
    }

    private func dropParkedIfIdle() {
        guard !parked.isEmpty, presentedViewController == nil else { return }
        for hosting in parked {
            hosting.willMove(toParent: nil)
            hosting.view.removeFromSuperview()
            hosting.removeFromParent()
        }
        parked = []
    }

    // MARK: - Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let offsetY = scrollView.contentOffset.y
        if abs(offsetY - lastOffsetY) > 0.01 {
            ChatViewportWatch.shared.offsetMoved(
                from: lastOffsetY, to: offsetY, viewportHeight: scrollView.bounds.height,
                byUser: scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
            )
            lastOffsetY = offsetY
        }
        guard attached else { return }
        scroller.surfaceScrolled()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard attached else { return }
        scroller.surfaceScrolled()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard attached else { return }
        scroller.surfaceScrolled()
    }

    /// The status bar's tap goes to the top the way the title's does.
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        ChatViewportWatch.shared.command("explicitTop (status bar)")
        scroller.explicitTopRequested()
        return false
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard attached else { return }
        switch recognizer.state {
        case .began:
            ChatViewportTrace.shared.log(TranscriptTouchTrace.dragLine(.began, offset: collectionView.contentOffset.y))
            dripPlayer.stop()
            scroller.userDragBegan()
        case .ended, .cancelled, .failed:
            ChatViewportTrace.shared.log(TranscriptTouchTrace.dragLine(recognizer.state, offset: collectionView.contentOffset.y))
            scroller.userDragEnded()
        default:
            break
        }
    }

    @objc private func handleBackgroundTap() {
        ReturnKeyTextView.putAwayFocus()
    }

    // MARK: - ⌘V on a Mac (issue 1692)

    /// The composer ⌘V here pastes into; nil takes none.
    var pasteTarget: ComposerPasteTarget?
    private var pasteTap: UITapGestureRecognizer?

    /// After a click that left nobody the keys (a click on the transcript
    /// puts the composer's focus away), the transcript takes them, so ⌘V
    /// still has somewhere to go. A click that selected text, or that a
    /// field took, keeps its own.
    @objc private func takeKeysAfterClick() {
        // After the click's own handling: a row's tap puts focus away too.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canBecomeFirstResponder, self.view.window != nil,
                  FirstResponderProbe.current == nil else { return }
            _ = self.becomeFirstResponder()
        }
    }

    override var canBecomeFirstResponder: Bool {
        pasteTarget != nil && ComposerLayout.transcriptTakesPaste()
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            return pasteTarget != nil && ComposerLayout.transcriptTakesPaste() && ComposerPaste.clipboardHasSomething
        }
        return super.canPerformAction(action, withSender: sender)
    }

    /// ⌘V (or Edit › Paste) with the transcript holding the keys: the
    /// conversation's composer takes focus and the paste.
    override func paste(_ sender: Any?) {
        // A Mac's alone: an iPhone or iPad keeps ⌘V doing nothing here,
        // so it never brings the on-screen keyboard up.
        guard let pasteTarget, ComposerLayout.transcriptTakesPaste() else { return }
        ComposerPaste.requests.send(pasteTarget)
    }

    /// Only touches on the collection view itself: one on a row is the
    /// row's. The Mac's click that leaves the transcript the keys hears
    /// them all.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let pasteTap, gestureRecognizer === pasteTap { return true }
        return touch.view === collectionView
    }

    /// The Mac's click recognizer never takes a click from anyone else's.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if let pasteTap { return gestureRecognizer === pasteTap || otherGestureRecognizer === pasteTap }
        return false
    }
}

/// The transcript's collection view: the scroller's surface, reading the
/// layout's frames.
@MainActor
final class TranscriptCollectionView: UICollectionView, TranscriptScrollSurface {
    var didLayout: (() -> Void)?

    private var transcriptLayout: TranscriptLayout? { collectionViewLayout as? TranscriptLayout }
    /// True while UIKit is applying a new `contentSize`: UIScrollView's
    /// `_adjustContentOffsetIfNecessary` otherwise clamps or starts an
    /// animated scroll (`performWhileAnimatingAutomaticContentOffsetAdjustments:`)
    /// before TranscriptScroller places the offset (#3872).
    private var isUpdatingContentSize = false
    /// True while `setContentOffsetY(_:animated:)` writes: the scroller's own
    /// offset always lands, even when a pass reaches it while a `contentSize`
    /// update is in flight, rather than being dropped as UIKit's (#4069).
    private var isScrollerWriting = false
    private var isInLayoutSubviews = false

    override func layoutSubviews() {
        let wasInLayout = isInLayoutSubviews
        isInLayoutSubviews = true
        super.layoutSubviews()
        // Restored before the scroller's pass: a write dropped inside
        // `layoutSubviews()` is followed by that pass, but one dropped during
        // the pass has no later layout coming, so it must ask for one.
        isInLayoutSubviews = wasInLayout
        didLayout?()
    }

    override var contentSize: CGSize {
        get { super.contentSize }
        set {
            let wasUpdating = isUpdatingContentSize
            isUpdatingContentSize = true
            defer { isUpdatingContentSize = wasUpdating }
            super.contentSize = newValue
        }
    }

    override var contentOffset: CGPoint {
        get { super.contentOffset }
        set {
            // TranscriptScroller owns the offset when content shrinks: UIKit's
            // automatic clamp from `setContentSize:` would move the offset
            // before the scroller's pass and corrupt a browsing reader's anchor.
            if isUpdatingContentSize, !isScrollerWriting, didLayout != nil {
                if !isInLayoutSubviews { setNeedsLayout() }
                noteDroppedUIKitOffsetWrite(newValue)
                return
            }
            super.contentOffset = newValue
        }
    }

    override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
        // Inside `layoutSubviews()`, UIKit wraps `setContentSize:` in
        // `performWhileAnimatingAutomaticContentOffsetAdjustments:`, starting a
        // `UIScrollViewScrollAnimation` toward the shrunk end (#3872). Ignore
        // it so the scroller's pass right after `super.layoutSubviews()` owns
        // placement cleanly.
        if isUpdatingContentSize, !isScrollerWriting, didLayout != nil {
            if !isInLayoutSubviews { setNeedsLayout() }
            noteDroppedUIKitOffsetWrite(contentOffset)
            return
        }
        super.setContentOffset(contentOffset, animated: animated)
    }

    var contentOffsetY: CGFloat { contentOffset.y }
    var contentHeight: CGFloat { contentSize.height }
    var viewportHeight: CGFloat { bounds.height }
    var insetTop: CGFloat { adjustedContentInset.top }
    var insetBottom: CGFloat { adjustedContentInset.bottom }
    var reservedContentHeight: CGFloat { transcriptLayout?.appliedReserve ?? 0 }
    var rowsHeight: CGFloat { transcriptLayout?.rowsHeight ?? contentSize.height }

    /// Records an offset write the transcript ignores, so a field trace shows
    /// one no scroller pass followed (#4069). The scroller's own writes never
    /// come through here: they set `isScrollerWriting` first.
    private func noteDroppedUIKitOffsetWrite(_ offset: CGPoint) {
        ChatViewportTrace.shared.log(
            "collection view dropped UIKit offset y=\(Int(offset.y.rounded())) during contentSize update"
        )
    }

    #if DEBUG
    /// Runs `body` inside a `contentSize` update, as UIKit does inside
    /// `setContentSize:` when it clamps the offset, so a test can hold a
    /// UIKit-style write and the scroller's apart (#4069). Test-only.
    func simulatingContentSizeUpdateForTesting(_ body: () -> Void) {
        let wasUpdating = isUpdatingContentSize
        isUpdatingContentSize = true
        defer { isUpdatingContentSize = wasUpdating }
        body()
    }
    #endif

    func setContentOffsetY(_ y: CGFloat, animated: Bool) {
        let target = CGPoint(x: contentOffset.x, y: y)
        let wasScrollerWriting = isScrollerWriting
        isScrollerWriting = true
        defer { isScrollerWriting = wasScrollerWriting }
        if animated {
            setContentOffset(target, animated: true)
        } else if isTracking || isDecelerating {
            // Not setContentOffset(_:animated: false), which stops a fling.
            contentOffset = target
        } else {
            // Cancels any in-flight scroll animation (UIKit's or a cancelled
            // animated move): assigning `contentOffset` directly leaves a
            // `UIScrollViewScrollAnimation` running and shifts its endpoints
            // by the delta (#3872).
            setContentOffset(target, animated: false)
        }
    }

    func frame(ofRow id: String) -> TranscriptRowFrame? {
        transcriptLayout?.rowFrame(id)
    }

    func rows(crossing band: ClosedRange<CGFloat>) -> [TranscriptRowFrame] {
        transcriptLayout?.rows(crossing: band) ?? []
    }

    func reserveContentHeight(_ height: CGFloat) {
        transcriptLayout?.reserveContentHeight(height)
    }
}

/// One row's cell: the row draws in a hosting controller of the cell's,
/// kept while the cell is reused for other rows.
final class TranscriptCell: UICollectionViewCell {
    static let reuseIdentifier = "TranscriptCell"

    private(set) var hosting: UIHostingController<TranscriptCellRoot>?
    private(set) var hostedRowID: String?
    /// The size the hosted row last reported drawing at (its
    /// onGeometryChange), for the row and content shown now. The cell's
    /// measurement goes by it once there is one: a row whose fresh
    /// measurement disagrees with how it draws (a Bot Chat's run of steps
    /// measured 889.7 and drew at 1037) otherwise has the two take turns,
    /// each one laying the transcript out again inside the same pass, and
    /// the main thread never gets back to its run loop (build 265's
    /// watchdog kill swiping out of a Bot Chat).
    private(set) var drawnSize: CGSize?
    /// Whether the transcript already holds a row's height at a width,
    /// measured since the row last drew something else: a cell showing it
    /// again (scrolling back over rows already seen) takes that height
    /// instead of measuring the row's SwiftUI content once more, which was
    /// most of a long chat's per-row cost on every pass (issue 1763).
    /// The layout forgets them all when the chat's environment changes
    /// (TranscriptLayout.forgetCurrentMeasurements).
    var knowsHeight: (@MainActor (String, CGFloat) -> Bool)?

    /// The row draws inside it, cut off at the cell's top and bottom, so a
    /// row never draws over the rows above or under it: a row that grows
    /// (a fold opened, a reply streaming in) shows its new part once the
    /// pass it asks for gives the cell its height (`rowResized`). Beside
    /// the row it reaches `sideOverhang` past the cell, so a row's shadow
    /// (a sent message's bubble) isn't cut off. A card's text was drawn
    /// over the rows under it while it folded (an App Store review of build
    /// 259, 2026-11-13).
    private let clipView = UIView()
    private static let sideOverhang: CGFloat = 64

    /// The view the hosted row's view is in (TranscriptBlankWatch).
    var rowContainer: UIView { clipView }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        clipView.backgroundColor = .clear
        clipView.clipsToBounds = true
        clipView.frame = contentView.bounds.insetBy(dx: -Self.sideOverhang, dy: 0)
        clipView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(clipView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Shows `root` in the cell, in a hosting controller that is a child of
    /// `parent`'s.
    func host(_ root: TranscriptCellRoot, rowID: String, in parent: UIViewController) {
        let otherRow = hostedRowID != rowID
        hostedRowID = rowID
        // Another row, or the same row drawing something else: measured
        // afresh until it reports how it draws.
        drawnSize = nil
        var root = root
        let resized = root.resized
        root.resized = { [weak self] size in
            if let self, self.hostedRowID == rowID { self.drawnSize = size }
            resized(size)
        }
        if let hosting {
            guard otherRow else {
                hosting.rootView = root
                return
            }
            // Another row in a reused cell draws at once. Reused inside an
            // animated update, the last row's content would animate into
            // this one's, drawn across both.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                hosting.rootView = root
                // Drawn now, in this transaction: left for the next pass,
                // it would draw in the update's animation all the same.
                hosting.view.setNeedsLayout()
                hosting.view.layoutIfNeeded()
            }
            return
        }
        let hosting = UIHostingController(rootView: root)
        // The transcript's insets keep rows clear of the bars; a cell under
        // one mustn't pad its row as well.
        hosting.safeAreaRegions = []
        hosting.view.backgroundColor = .clear
        hosting.view.frame = clipView.bounds.insetBy(dx: Self.sideOverhang, dy: 0)
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        parent.addChild(hosting)
        clipView.addSubview(hosting.view)
        hosting.didMove(toParent: parent)
        self.hosting = hosting
    }

    /// The chat's environment changed: the row takes it in place, its
    /// content as it is.
    func updateEnvironment(_ environment: TranscriptCellEnvironment) {
        guard let hosting, hosting.rootView.rowEnvironment != environment else { return }
        // It may draw at another height (a text size): measured afresh.
        drawnSize = nil
        hosting.rootView.rowEnvironment = environment
    }

    /// The hosting controller, out of the cell, for one that must keep
    /// showing its row; the cell makes a new one when next shown.
    func releaseHosting() -> UIHostingController<TranscriptCellRoot>? {
        let released = hosting
        hosting = nil
        hostedRowID = nil
        drawnSize = nil
        return released
    }

    /// The row's height at the cell's width, the gap above it included:
    /// the height it reported drawing at this width (`drawnSize`), else its
    /// SwiftUI ideal height.
    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        guard let hosting else { return layoutAttributes }
        let width = layoutAttributes.size.width
        let size: CGSize
        if let drawnSize, abs(drawnSize.width - width) <= 0.5 {
            size = drawnSize
        } else if let hostedRowID, knowsHeight?(hostedRowID, width) == true {
            // Its frame already has the height it measured.
            return layoutAttributes
        } else {
            size = hosting.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        }
        guard size.height > 0, size.height.isFinite, abs(size.height - layoutAttributes.size.height) > 0.5,
              let attributes = layoutAttributes.copy() as? UICollectionViewLayoutAttributes else { return layoutAttributes }
        attributes.size.height = size.height
        return attributes
    }
}

/// A row's root in its cell: the row centered in the column, as in the
/// stack, under the gap above it (TranscriptLayout.rowGap), at its ideal
/// height, which it reports when it changes (a picture loading, a card
/// taking its height, a reply streaming in). Keyed by the row's id, so a
/// cell reused for another row starts that row's state afresh.
struct TranscriptCellRoot: View {
    let rowID: String
    let content: AnyView
    /// What the row reads of the chat's environment; a change is set here
    /// in place (TranscriptCell.updateEnvironment).
    var rowEnvironment: TranscriptCellEnvironment
    let appState: AppState
    /// The row's drawn size changed; the cell hears it first (`drawnSize`).
    var resized: @MainActor (CGSize) -> Void

    var body: some View {
        TranscriptCellLayout {
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity)
                .padding(.top, TranscriptLayout.rowGap)
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { size in
                    MainActor.assumeIsolated { resized(size) }
                }
        }
        // A tap on the row that no control in it takes puts the keyboard
        // away, as one on the transcript did.
        .contentShape(Rectangle())
        .onTapGesture {
            ReturnKeyTextView.putAwayFocus()
        }
        .transcriptCellEnvironment(rowEnvironment)
        .environmentObject(appState)
        .id(rowID)
    }
}

/// The row in its cell. Measured (the cell asks with no height, or one no
/// row reaches), it's the row's ideal height at the cell's width. Drawn,
/// it's the cell's frame, the row at its top at its ideal height: a row
/// that grows draws down from its top at once (cut off at the cell's
/// bottom, TranscriptCell) while the cell takes its new height in the next
/// pass, where the hosting controller would center it in the old frame
/// meanwhile and move it up and back.
private struct TranscriptCellLayout: Layout {
    /// A proposed height at least this tall is a measurement's.
    private static let measuringHeight: CGFloat = 1e7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let row = subviews.first else { return .zero }
        let width = proposal.width ?? row.sizeThatFits(.unspecified).width
        if let height = proposal.height, height < Self.measuringHeight {
            return CGSize(width: width, height: height)
        }
        return CGSize(width: width, height: row.sizeThatFits(ProposedViewSize(width: width, height: nil)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: nil)
        )
    }
}

/// What a transcript does with the rows each update hands it.
///
/// Under a Bot Chat's cover it builds none (`holds`): the chat open before
/// is about to be replaced, and laying out its rows there cost a device
/// trace some 80 ms of the open (2026-11-24). Once the chat changed, the
/// rows it's handed are still the chat left's for a pass or more
/// (`TranscriptRowsOfChatLeft`): they aren't built again under the new
/// conversation, but wait for the new chat's own, which then draw in full,
/// as another conversation's rows do.
struct TranscriptRowsPass {
    enum Action: Equatable {
        /// Nothing is built.
        case hold
        /// The chat left's rows stay as the cells have them.
        case keepCarried
        /// The rows are drawn: every one again when the cells hold another
        /// conversation's.
        case apply(redrawingAll: Bool)
    }

    private var chatLeft = TranscriptRowsOfChatLeft()
    private var conversation: String?
    private var rows: [TranscriptRow] = []
    /// The chat left's own rows, whole: ids alone don't tell two chats
    /// apart (a row's can be its place in the chat), so rows are kept
    /// undrawn only while they are these, text and all.
    private var carried: [TranscriptRow] = []
    /// The chat changed while rows were held, not yet told.
    private var changedWhileHeld = false
    /// The cells hold another conversation's rows, or none of this one's.
    private var owesRedraw = false
    /// The rows handed in are still the chat left's.
    private(set) var showsRowsOfChatLeft = false

    /// `conversationChanged`: another chat's rows are handed in than last
    /// drawn, told on the first pass that isn't held.
    mutating func update(rows: [TranscriptRow], conversation: String, holds: Bool) -> (action: Action, conversationChanged: Bool) {
        let changed = self.conversation != nil && self.conversation != conversation
        if changed {
            chatLeft.chatChanged(showing: self.rows)
            carried = self.rows.filter(\.isChatRow)
        }
        self.conversation = conversation
        self.rows = rows
        if holds {
            changedWhileHeld = changedWhileHeld || changed
            return (.hold, false)
        }
        let conversationChanged = changed || changedWhileHeld
        changedWhileHeld = false
        if conversationChanged { owesRedraw = true }
        showsRowsOfChatLeft = chatLeft.areStill(rows)
        if owesRedraw, showsRowsOfChatLeft, !carried.isEmpty, rows.filter(\.isChatRow) == carried {
            return (.keepCarried, conversationChanged)
        }
        carried = []
        let redrawingAll = owesRedraw
        owesRedraw = false
        return (.apply(redrawingAll: redrawingAll), conversationChanged)
    }
}
