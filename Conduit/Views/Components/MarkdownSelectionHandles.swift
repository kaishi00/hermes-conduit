import SwiftUI
import UIKit

/// Cross-block selection chrome: draggable endpoint handles and a copy pill
/// (with Quote beside Copy inside a chat, #385, and Pin on a reply that can
/// be pinned, #1147) positioned at the true
/// selection endpoints anywhere in the message. The
/// system's native handles cannot leave the text view that owns them, so a
/// cross-segment selection takes over with coordinator-owned handles once
/// the gesture ends, and keeps them if a handle drag brings it back inside
/// one block. Selections that never left their block never show this chrome
/// and keep the fully native handles and menu.
struct MarkdownSelectionHandleOverlay: UIViewRepresentable {
    @ObservedObject var coordinator: MarkdownSelectionCoordinator

    func makeUIView(context: Context) -> MarkdownSelectionHandleContainerView {
        let view = MarkdownSelectionHandleContainerView(frame: .zero)
        view.coordinator = coordinator
        view.quoteAction = context.environment.chatQuoteAction
        return view
    }

    func updateUIView(_ uiView: MarkdownSelectionHandleContainerView, context: Context) {
        uiView.coordinator = coordinator
        uiView.quoteAction = context.environment.chatQuoteAction
        uiView.setNeedsLayout()
    }

    /// Without this, SwiftUI sizes the overlay from the UIKit view's
    /// autolayout fitting size — a fraction of the content height — and
    /// handles laid out below that line render fine but can never be
    /// hit-tested. The overlay must match the content proposal exactly.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MarkdownSelectionHandleContainerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? uiView.bounds.width, height: proposal.height ?? uiView.bounds.height)
    }
}

final class MarkdownSelectionHandleContainerView: UIView, UIGestureRecognizerDelegate {
    weak var coordinator: MarkdownSelectionCoordinator? {
        didSet {
            if coordinator !== oldValue { installChromeIfNeeded() }
            setNeedsLayout()
        }
    }

    /// Inside a chat, the pill also offers Quote, which puts the selection
    /// in the composer (#385).
    var quoteAction: ChatQuoteAction? {
        didSet { setNeedsLayout() }
    }

    private(set) var anchorHandle: MarkdownSelectionHandleView?
    private(set) var focusHandle: MarkdownSelectionHandleView?
    private(set) var copyPill: UIButton?
    private(set) var quotePill: UIButton?
    private(set) var pinPill: UIButton?
    private(set) var copyPillBackdrop: UIVisualEffectView?
    private(set) var copyFeedbackLabel: UILabel?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = true
        clipsToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The container itself is transparent to touches so the text beneath
    /// keeps working; only the handles and the pill accept hits.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        // Where both handles' touch areas reach (a short selection, or its
        // ends on lines close together), the one whose knob is nearer the
        // finger: the end handle, laid over the start, took every touch
        // there, so grabbing the start dragged the end (issue 3378).
        if view is MarkdownSelectionHandleView, let nearer = nearerHandle(to: point) {
            return nearer
        }
        return view === self ? nil : view
    }

    private func nearerHandle(to point: CGPoint) -> MarkdownSelectionHandleView? {
        let reaching = [anchorHandle, focusHandle].compactMap { $0 }.filter { handle in
            !handle.isHidden && handle.point(inside: convert(point, to: handle), with: nil)
        }
        guard reaching.count == 2 else { return reaching.first }
        let anchorKnob = convert(reaching[0].knobCenter, from: reaching[0])
        let focusKnob = convert(reaching[1].knobCenter, from: reaching[1])
        return Self.anchorIsNearer(to: point, anchorKnob: anchorKnob, focusKnob: focusKnob) ? reaching[0] : reaching[1]
    }

    /// Whether a touch at `point` is nearer the anchor's knob than the
    /// focus's; a tie goes to the focus, the end last moved.
    static func anchorIsNearer(to point: CGPoint, anchorKnob: CGPoint, focusKnob: CGPoint) -> Bool {
        func distance(_ knob: CGPoint) -> CGFloat { hypot(point.x - knob.x, point.y - knob.y) }
        return distance(anchorKnob) < distance(focusKnob)
    }

    private var copyFeedbackResetWorkItem: DispatchWorkItem?
    /// Copy's width while it shows the checkmark, so the Quote beside it
    /// does not slide under the "Copied" label.
    private var copyPillWidthDuringFeedback: CGFloat?
    private var repositioningDisplayLink: CADisplayLink?
    private var lastAnchorCaret: CGRect?
    private var lastFocusCaret: CGRect?
    private var lastScrollPosition: CGPoint?
    /// The selection the pin pill's title was worked out for, so the
    /// repositioning layouts don't re-read the selected text each frame.
    /// Keyed by the pins' revision too, so a pin made elsewhere while the
    /// selection shows flips the title.
    private var pinTitleSelection: (
        anchor: MarkdownSelectionEndpoint, focus: MarkdownSelectionEndpoint, revision: Int, pinned: Bool
    )?
    /// A handle is being dragged: the pin title waits for the drop rather
    /// than reading the selected text every frame.
    private var isDraggingHandle = false
    /// Where the finger landed on each handle, in the window, and how far
    /// the handle's line sat from it then. A drag moves the endpoint by the
    /// finger's travel from there: the knob hangs below the line and its
    /// touch area reaches 28 pt past it, so reading the finger itself as
    /// the endpoint jumped it a line or more down at the first move, and a
    /// short selection collapsed or flipped (issue 3378).
    private var handleTouchDown: [ObjectIdentifier: CGPoint] = [:]
    private var grabOffsets: [ObjectIdentifier: CGVector] = [:]

    override func layoutSubviews() {
        super.layoutSubviews()

        guard
            let coordinator,
            let window,
            coordinator.drawsSelectionChrome,
            let anchor = coordinator.activeAnchorEndpoint,
            let focus = coordinator.activeFocusEndpoint
        else {
            subviews.forEach { $0.isHidden = true }
            stopRepositioningDisplayLink()
            // The next selection sizes Copy afresh.
            copyPillWidthDuringFeedback = nil
            return
        }

        let anchorCaret = coordinator.caretRect(for: anchor, in: window)
        let focusCaret = coordinator.caretRect(for: focus, in: window)
        guard let anchorCaret, let focusCaret else {
            subviews.forEach { $0.isHidden = true }
            stopRepositioningDisplayLink()
            return
        }
        lastAnchorCaret = anchorCaret
        lastFocusCaret = focusCaret

        anchorHandle?.isHidden = false
        focusHandle?.isHidden = false
        // Quote shows inside a chat while the composer takes input.
        let quote = quoteAction?.isAvailable == true ? quotePill : nil
        // Pin shows on a reply whose passages can be pinned, as Unpin
        // when the selection is a pinned passage.
        let pinAction = coordinator.pinReplyAction
        let pin = pinAction != nil ? pinPill : nil
        if let pinAction, let pin {
            updatePinTitle(pin, action: pinAction, coordinator: coordinator, anchor: anchor, focus: focus)
        }
        copyPill?.isHidden = false
        quotePill?.isHidden = quote == nil
        pinPill?.isHidden = pin == nil
        copyPillBackdrop?.isHidden = false
        startRepositioningDisplayLink()

        positionHandle(anchorHandle, atCaret: anchorCaret)
        positionHandle(focusHandle, atCaret: focusCaret)
        // Named by where each sits, not by which end the drag started
        // from: a selection dragged backward has its anchor at the end.
        let anchorIsStart = coordinator.anchorComesFirst
        anchorHandle?.accessibilityLabel = Self.handleLabel(isStart: anchorIsStart)
        focusHandle?.accessibilityLabel = Self.handleLabel(isStart: !anchorIsStart)

        if let pill = copyPill {
            let copyFitted = pill.intrinsicContentSize
            let copyWidth = copyPillWidthDuringFeedback ?? copyFitted.width
            // Quote sits right of Copy on the same backdrop.
            let quoteFitted = quote?.intrinsicContentSize ?? .zero
            let pinFitted = pin?.intrinsicContentSize ?? .zero
            let pillSize = CGSize(
                width: copyWidth + quoteFitted.width + pinFitted.width,
                height: max(32, copyFitted.height, quoteFitted.height, pinFitted.height)
            )
            // Anchor to the focus end — the endpoint the finger last touched
            // — so the pill is always near the user's hand. For selections
            // taller than the screen this keeps it in view instead of pinned
            // to the distant start, and the clamp keeps it inside the
            // container where hit-testing can reach it.
            let focusLocal = convert(focusCaret, from: window)
            let pillX = min(max(8, focusLocal.midX - pillSize.width / 2), max(8, bounds.width - pillSize.width - 8))
            let pillY = min(max(4, focusLocal.minY - pillSize.height - 10), max(4, bounds.height - pillSize.height - 4))
            pill.frame = CGRect(x: pillX, y: pillY, width: copyWidth, height: pillSize.height)
            quote?.frame = CGRect(x: pill.frame.maxX, y: pillY, width: quoteFitted.width, height: pillSize.height)
            pin?.frame = CGRect(
                x: pill.frame.maxX + quoteFitted.width,
                y: pillY,
                width: pinFitted.width,
                height: pillSize.height
            )
            copyPillBackdrop?.frame = CGRect(origin: CGPoint(x: pillX, y: pillY), size: pillSize)
            if let feedback = copyFeedbackLabel {
                feedback.sizeToFit()
                feedback.frame = CGRect(
                    x: pill.frame.minX + 10,
                    y: pill.frame.midY - feedback.frame.height / 2,
                    width: feedback.frame.width,
                    height: feedback.frame.height
                )
            }
        }
    }

    private func positionHandle(_ handle: MarkdownSelectionHandleView?, atCaret caret: CGRect) {
        guard let handle else { return }
        let local = convert(caret, from: window ?? self)
        // The knob (lower 12pt of the 20pt view) tucks just under the text
        // line; the stem rises through it.
        handle.center = CGPoint(
            x: local.midX,
            y: local.maxY - 2
        )
    }

    private func installChromeIfNeeded() {
        guard anchorHandle == nil, coordinator != nil else { return }

        let anchor = MarkdownSelectionHandleView(role: .anchor)
        anchor.accessibilityIdentifier = "selection.handle.anchor"
        let focus = MarkdownSelectionHandleView(role: .focus)
        focus.accessibilityIdentifier = "selection.handle.focus"

        let anchorPan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        anchorPan.cancelsTouchesInView = false
        anchorPan.delegate = self
        anchor.addGestureRecognizer(anchorPan)
        let focusPan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        focusPan.cancelsTouchesInView = false
        focusPan.delegate = self
        focus.addGestureRecognizer(focusPan)

        // Liquid Glass on iOS 26, adaptive thick material on older systems;
        // both read correctly in light and dark mode with label-colored
        // content, like the system edit menu.
        let pillEffect: UIVisualEffect
        if #available(iOS 26.0, *) {
            pillEffect = UIGlassEffect()
        } else {
            pillEffect = UIBlurEffect(style: .systemThickMaterial)
        }
        let pillBackdrop = UIVisualEffectView(effect: pillEffect)
        pillBackdrop.isUserInteractionEnabled = false
        pillBackdrop.layer.cornerRadius = 18
        pillBackdrop.layer.cornerCurve = .continuous
        pillBackdrop.clipsToBounds = true
        pillBackdrop.layer.shadowColor = UIColor.black.cgColor
        pillBackdrop.layer.shadowOpacity = 0.18
        pillBackdrop.layer.shadowRadius = 5
        pillBackdrop.layer.shadowOffset = CGSize(width: 0, height: 2)

        var pillConfiguration = UIButton.Configuration.plain()
        pillConfiguration.title = AppLocalization.string("Copy")
        pillConfiguration.image = UIImage(systemName: "doc.on.doc")
        pillConfiguration.imagePlacement = .leading
        pillConfiguration.imagePadding = 6
        pillConfiguration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 16)
        pillConfiguration.baseForegroundColor = .label

        let pill = UIButton(configuration: pillConfiguration)
        pill.accessibilityIdentifier = "selection.copyPill"
        pill.addAction(UIAction { [weak self] _ in
            self?.copyActiveSelection()
        }, for: .touchUpInside)

        var quoteConfiguration = pillConfiguration
        quoteConfiguration.title = AppLocalization.string("Quote", table: .chat)
        quoteConfiguration.image = UIImage(systemName: "text.quote")
        quoteConfiguration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 16)

        let quote = UIButton(configuration: quoteConfiguration)
        quote.accessibilityIdentifier = "selection.quotePill"
        quote.addAction(UIAction { [weak self] _ in
            self?.quoteActiveSelection()
        }, for: .touchUpInside)

        var pinConfiguration = quoteConfiguration
        pinConfiguration.title = AppLocalization.string("Pin")
        pinConfiguration.image = UIImage(systemName: "pin")

        let pin = UIButton(configuration: pinConfiguration)
        pin.accessibilityIdentifier = "selection.pinPill"
        pin.addAction(UIAction { [weak self] _ in
            self?.pinActiveSelection()
        }, for: .touchUpInside)

        let feedback = UILabel()
        feedback.text = AppLocalization.string("Copied")
        feedback.textColor = .label
        feedback.font = .systemFont(ofSize: 12, weight: .semibold)
        feedback.isHidden = true

        [anchor, focus, pillBackdrop, pill, quote, pin, feedback].forEach {
            $0.isHidden = true
            $0.translatesAutoresizingMaskIntoConstraints = true
            addSubview($0)
        }

        anchor.onAccessibilityAdjust = { [weak self] step in self?.moveEndpoint(role: .anchor, by: step) }
        focus.onAccessibilityAdjust = { [weak self] step in self?.moveEndpoint(role: .focus, by: step) }

        anchorHandle = anchor
        focusHandle = focus
        copyPill = pill
        quotePill = quote
        pinPill = pin
        copyPillBackdrop = pillBackdrop
        copyFeedbackLabel = feedback
    }

    private func moveEndpoint(role: MarkdownSelectionHandleView.Role, by step: Int) {
        guard let coordinator else { return }
        if role == .anchor, let anchor = coordinator.activeAnchorEndpoint {
            let offset = anchor.offset + step
            coordinator.updateAnchorSelection(
                segmentID: anchor.segmentID,
                offset: offset,
                windowPoint: .zero
            )
            anchorHandle?.accessibilityValue = Self.endpointAccessibilityValue(anchor.segmentID, offset: offset)
        } else if role == .focus, let focus = coordinator.activeFocusEndpoint {
            let offset = focus.offset + step
            coordinator.updateSelection(
                segmentID: focus.segmentID,
                offset: offset,
                windowPoint: .zero
            )
            focusHandle?.accessibilityValue = Self.endpointAccessibilityValue(focus.segmentID, offset: offset)
        }
        setNeedsLayout()
    }

    private static func handleLabel(isStart: Bool) -> String {
        isStart
            ? AppLocalization.string("Selection start handle", table: .chat)
            : AppLocalization.string("Selection end handle", table: .chat)
    }

    private static func endpointAccessibilityValue(_ segmentID: String, offset: Int) -> String {
        // VoiceOver position of a selection endpoint. A position, not a
        // count: String(offset) keeps it out of plural rules.
        AppLocalization.string("character \(String(offset))", table: .chat)
    }

    /// The container sits outside the transcript scroll view, so nothing
    /// naturally triggers a relayout while the transcript scrolls and the
    /// chrome would stay pinned at stale window coordinates. A display link
    /// (running only while the chrome is visible) repositions it every frame.
    /// The display link retains its target and the container retains the
    /// link, so the only safe teardown is explicit: leaving the window,
    /// losing the selection, or having the coordinator swap out. Relying on
    /// deinit would leak — the cycle makes it unreachable while running —
    /// and a layout pass never fires once SwiftUI removes the overlay.
    private func startRepositioningDisplayLink() {
        guard repositioningDisplayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(repositionFromDisplayLink))
        link.add(to: .main, forMode: .common)
        repositioningDisplayLink = link
    }

    private func stopRepositioningDisplayLink() {
        repositioningDisplayLink?.invalidate()
        repositioningDisplayLink = nil
        lastAnchorCaret = nil
        lastFocusCaret = nil
        lastScrollPosition = nil
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopRepositioningDisplayLink()
        }
    }

    @objc private func repositionFromDisplayLink() {
        guard
            let coordinator,
            coordinator.drawsSelectionChrome,
            let anchor = coordinator.activeAnchorEndpoint,
            let focus = coordinator.activeFocusEndpoint,
            let window
        else {
            stopRepositioningDisplayLink()
            setNeedsLayout()
            return
        }

        // A resting selection must cost nothing per frame: compare the
        // transcript's scroll offset (nearly free) and only recompute caret
        // geometry — layoutIfNeeded plus glyph queries — when content has
        // actually moved.
        let scrollPosition = coordinator.transcriptScrollPosition()
        if let lastScrollPosition, scrollPosition == lastScrollPosition,
           lastAnchorCaret != nil, lastFocusCaret != nil {
            return
        }
        lastScrollPosition = scrollPosition

        let anchorCaret = coordinator.caretRect(for: anchor, in: window)
        let focusCaret = coordinator.caretRect(for: focus, in: window)
        if let anchorCaret, anchorCaret == lastAnchorCaret,
           let focusCaret, focusCaret == lastFocusCaret {
            return
        }
        setNeedsLayout()
    }

    /// Draggable chrome inside a scroll view: without this, the ancestor
    /// scroll pan claims any moving touch and the handles freeze.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer is UIPanGestureRecognizer
            && gestureRecognizer.view is MarkdownSelectionHandleView
            && otherGestureRecognizer is UIPanGestureRecognizer
            && !(otherGestureRecognizer.view is MarkdownSelectionHandleView)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let handle = gestureRecognizer.view as? MarkdownSelectionHandleView, let window {
            handleTouchDown[ObjectIdentifier(handle)] = touch.location(in: window)
        }
        return true
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        guard let window else { return }
        let point = pan.location(in: window)
        let role: MarkdownSelectionHandleView.Role = pan.view === anchorHandle ? .anchor : .focus

        // Each handle keeps its own: two fingers on a short selection's
        // two handles don't share one.
        guard let handle = pan.view else { return }
        let key = ObjectIdentifier(handle)

        switch pan.state {
        case .began:
            let touchDown = handleTouchDown[key] ?? point
            let offset = lineOffset(of: role, from: touchDown, in: window)
            grabOffsets[key] = offset
            handleDragMoved(role: role, windowPoint: point.offsetBy(offset))
        case .changed:
            handleDragMoved(role: role, windowPoint: point.offsetBy(grabOffsets[key] ?? .zero))
        case .ended, .cancelled:
            grabOffsets[key] = nil
            handleDragEnded()
        default:
            break
        }
    }

    /// From `touchDown` to the middle of the line where `role`'s endpoint
    /// sits.
    private func lineOffset(of role: MarkdownSelectionHandleView.Role, from touchDown: CGPoint, in window: UIWindow) -> CGVector {
        guard
            let coordinator,
            let endpoint = role == .anchor ? coordinator.activeAnchorEndpoint : coordinator.activeFocusEndpoint,
            let caret = coordinator.caretRect(for: endpoint, in: window)
        else { return .zero }
        return Self.grabOffset(touchDown: touchDown, caret: caret)
    }

    /// What a handle's drag adds to the finger to find its endpoint: from
    /// where the finger landed to the middle of the caret's line.
    static func grabOffset(touchDown: CGPoint, caret: CGRect) -> CGVector {
        CGVector(dx: caret.midX - touchDown.x, dy: caret.midY - touchDown.y)
    }

    func handleDragMoved(role: MarkdownSelectionHandleView.Role, windowPoint: CGPoint) {
        guard let coordinator else { return }
        isDraggingHandle = true
        if role == .anchor {
            coordinator.updateAnchorSelection(windowPoint: windowPoint)
        } else {
            coordinator.updateSelection(windowPoint: windowPoint)
        }
        setNeedsLayout()
    }

    func handleDragEnded() {
        isDraggingHandle = false
        coordinator?.endSelection()
        setNeedsLayout()
    }

    /// Puts the whole cross-block selection in the composer as a quote and
    /// clears it, which hides this chrome.
    func quoteActiveSelection() {
        guard
            let coordinator,
            let quoteAction,
            quoteAction.isAvailable,
            coordinator.hasActiveSelection
        else { return }
        let selected = coordinator.copiedAttributedTextForActiveSelection().string
        guard selected.contains(where: { !$0.isWhitespace }) else { return }
        // The reply it was selected in, where the passage is marked.
        let messageID = coordinator.pinReplyAction?.messageID
        // A selection dragged back into one block marks its own showing,
        // as the text view's menu does (#4654's review).
        let occurrence = coordinator.quoteOccurrenceForActiveSelection(of: selected)
        coordinator.clearSelection()
        setNeedsLayout()
        quoteAction(selected, inMessage: messageID, occurrence: occurrence)
    }

    /// Pins the whole cross-block selection as a passage of its reply, or
    /// unpins it when it is one (#1147), and clears it, which hides this
    /// chrome.
    func pinActiveSelection() {
        guard
            let coordinator,
            let pinAction = coordinator.pinReplyAction,
            coordinator.hasActiveSelection
        else { return }
        let selected = coordinator.copiedAttributedTextForActiveSelection().string
        guard selected.contains(where: { !$0.isWhitespace }) else { return }
        coordinator.clearSelection()
        pinTitleSelection = nil
        setNeedsLayout()
        pinAction.togglePassage(selected)
    }

    private func updatePinTitle(
        _ pin: UIButton,
        action: ChatPinReplyAction,
        coordinator: MarkdownSelectionCoordinator,
        anchor: MarkdownSelectionEndpoint,
        focus: MarkdownSelectionEndpoint
    ) {
        let revision = PinnedRepliesRevision.value
        let pinned: Bool
        if let cached = pinTitleSelection,
           isDraggingHandle || (cached.anchor == anchor && cached.focus == focus && cached.revision == revision) {
            pinned = cached.pinned
        } else {
            pinned = action.isPinned(passage: coordinator.copiedAttributedTextForActiveSelection().string)
            pinTitleSelection = (anchor, focus, revision, pinned)
        }
        let title = AppLocalization.string(pinned ? "Unpin" : "Pin")
        guard pin.configuration?.title != title else { return }
        var configuration = pin.configuration
        configuration?.title = title
        configuration?.image = UIImage(systemName: pinned ? "pin.slash" : "pin")
        pin.configuration = configuration
    }

    private func copyActiveSelection() {
        guard
            let coordinator,
            coordinator.hasActiveSelection
        else { return }
        let copied = coordinator.copiedAttributedTextForActiveSelection()
        guard copied.length > 0 else { return }

        // String-only, matching the copy paths proven to paste cross-app;
        // pairing the write with an RTF item made external paste targets
        // come up empty even though in-app reads showed the text.
        UIPasteboard.general.string = copied.string

        copyFeedbackResetWorkItem?.cancel()

        if let width = copyPill?.frame.width, width > 0, copyPillWidthDuringFeedback == nil {
            copyPillWidthDuringFeedback = width
        }
        copyFeedbackLabel?.isHidden = false
        if let pill = copyPill {
            var feedbackConfiguration = pill.configuration
            feedbackConfiguration?.title = nil
            feedbackConfiguration?.image = UIImage(systemName: "checkmark")
            feedbackConfiguration?.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)
            pill.configuration = feedbackConfiguration
        }

        let reset = DispatchWorkItem { [weak self] in
            self?.copyPillWidthDuringFeedback = nil
            self?.setNeedsLayout()
            self?.copyFeedbackLabel?.isHidden = true
            if let pill = self?.copyPill {
                var config = pill.configuration
                config?.title = AppLocalization.string("Copy")
                config?.image = UIImage(systemName: "doc.on.doc")
                config?.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 16)
                pill.configuration = config
            }
        }
        copyFeedbackResetWorkItem = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: reset)
    }
}

/// Bridges the coordinator's static "visible selection owner" to SwiftUI so
/// the chrome root re-renders when ownership changes between messages.
@MainActor
final class MarkdownSelectionChromeLocator: ObservableObject {
    static let shared = MarkdownSelectionChromeLocator()
    private init() {}

    func selectionOwnerDidChange() {
        objectWillChange.send()
    }
}

/// Window-level host for the selection chrome. Mounted once at the chat
/// screen root (and the selection fixture), it gives the handles and copy
/// pill a full-screen frame — content-sized overlays proved unreliable
/// (SwiftUI sized one to 200pt of a 330pt message, leaving lower handles
/// rendered but untouchable). Positions come from window-coordinate
/// conversion, so placement is correct regardless of where this sits.
struct MarkdownSelectionChromeRoot: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject private var locator = MarkdownSelectionChromeLocator.shared

    var body: some View {
        Group {
            if let coordinator = MarkdownSelectionCoordinator.activeCoordinator {
                MarkdownSelectionHandleOverlay(coordinator: coordinator)
            }
        }
    }
}

/// A single draggable selection endpoint: a small knob hanging just below
/// the caret line, mirroring the system handle silhouette.
final class MarkdownSelectionHandleView: UIView {
    enum Role {
        case anchor
        case focus
    }

    let role: Role
    /// VoiceOver adjustment: positive moves the endpoint forward one
    /// character, negative backward.
    var onAccessibilityAdjust: ((Int) -> Void)?

    init(role: Role) {
        self.role = role
        super.init(frame: CGRect(x: 0, y: 0, width: 14, height: 20))
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = true
        contentMode = .redraw
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 1.5
        layer.shadowOffset = CGSize(width: 0, height: 1)
        // Without this the views are invisible to the accessibility tree —
        // both VoiceOver and the UI tests' identifier queries.
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = role == .anchor ? AppLocalization.string("Selection start handle", table: .chat) : AppLocalization.string("Selection end handle", table: .chat)
    }

    override func accessibilityIncrement() {
        onAccessibilityAdjust?(1)
    }

    override func accessibilityDecrement() {
        onAccessibilityAdjust?(-1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Native-style hit slop: the 16x22 visual is far smaller than where a
    /// finger actually lands (a grab 14pt above the frame fell through in
    /// manual testing), so the touchable area extends well past the drawing.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -24, dy: -28).contains(point)
    }

    /// The knob's middle, in this view: the knob fills the lower 12 pt.
    var knobCenter: CGPoint {
        CGPoint(x: bounds.midX, y: bounds.maxY - 6)
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }

        // System silhouette: a thin stem rising from a solid knob that sits
        // just below the text line — the knob occupies the lower 12pt and
        // the stem reaches up to the top of the frame.
        let knob = CGRect(x: 1, y: 8, width: 12, height: 12)
        context.setFillColor(UIColor.systemBlue.cgColor)
        context.setStrokeColor(UIColor.systemBlue.cgColor)
        context.setLineWidth( 1.5)
        context.setLineCap(.round)

        context.move(to: CGPoint(x: knob.midX, y: 0))
        context.addLine(to: CGPoint(x: knob.midX, y: knob.minY + 1))
        context.strokePath()
        context.fillEllipse(in: knob)
    }
}

private extension CGPoint {
    func offsetBy(_ vector: CGVector) -> CGPoint {
        CGPoint(x: x + vector.dx, y: y + vector.dy)
    }
}
