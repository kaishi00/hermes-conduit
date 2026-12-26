import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A non-editable UIKit text surface gives chat text true character-range
/// selection on the iOS versions Conduit supports. SwiftUI's native text
/// selection API is intentionally kept for controls outside this surface,
/// but it cannot select a range within a Text view on older OS releases.
struct SelectableTextView: UIViewRepresentable {
    typealias UIViewType = SelectableTextViewHostView

    let attributedText: NSAttributedString
    let font: UIFont
    let textColor: UIColor
    let lineSpacing: CGFloat
    let maximumNumberOfLines: Int
    let wrapsLines: Bool
    let linkColor: UIColor
    /// Paragraph-style alignment applied to laid-out text, so it governs
    /// every wrapped line (Markdown table `:---:`/`---:` cells). `.natural`
    /// preserves the default for all other callers.
    let textAlignment: NSTextAlignment
    /// When set, the view self-sizes at a deterministic width derived from
    /// its content and this range (used by Markdown table cells), ignoring
    /// layout proposals. See `measuredSize(proposalWidth:textView:)`.
    let selfSizingWidthRange: ClosedRange<CGFloat>?
    let selectionCoordinator: MarkdownSelectionCoordinator?
    let selectionSegment: MarkdownSelectionSegmentDescriptor?
    /// Keeps the paragraph styles the text carries (a chat answer's run of
    /// prose blocks, each paragraph spaced and indented as its own block
    /// view would be); `lineSpacing` and `textAlignment` fill the rest.
    /// Off, they replace every paragraph's style.
    let keepsParagraphStyles: Bool
    /// A heading of a reply: VoiceOver's Headings rotor stops at it.
    private(set) var isHeading = false

    func heading(_ on: Bool) -> SelectableTextView {
        var view = self
        view.isHeading = on
        return view
    }

    init(
        attributedText: NSAttributedString,
        font: UIFont = .preferredFont(forTextStyle: .body),
        textColor: UIColor = .label,
        lineSpacing: CGFloat = 0,
        maximumNumberOfLines: Int = 0,
        wrapsLines: Bool = true,
        linkColor: UIColor = .link,
        textAlignment: NSTextAlignment = .natural,
        selfSizingWidthRange: ClosedRange<CGFloat>? = nil,
        selectionCoordinator: MarkdownSelectionCoordinator? = nil,
        selectionSegment: MarkdownSelectionSegmentDescriptor? = nil,
        keepsParagraphStyles: Bool = false
    ) {
        self.attributedText = attributedText
        self.font = font
        self.textColor = textColor
        self.lineSpacing = lineSpacing
        self.maximumNumberOfLines = maximumNumberOfLines
        self.wrapsLines = wrapsLines
        self.linkColor = linkColor
        self.textAlignment = textAlignment
        self.selfSizingWidthRange = selfSizingWidthRange
        self.selectionCoordinator = selectionCoordinator
        self.selectionSegment = selectionSegment
        self.keepsParagraphStyles = keepsParagraphStyles
    }

    init(
        attributedText: AttributedString,
        font: UIFont = .preferredFont(forTextStyle: .body),
        textColor: UIColor = .label,
        lineSpacing: CGFloat = 0,
        maximumNumberOfLines: Int = 0,
        wrapsLines: Bool = true,
        linkColor: UIColor = .link,
        textAlignment: NSTextAlignment = .natural,
        selfSizingWidthRange: ClosedRange<CGFloat>? = nil,
        selectionCoordinator: MarkdownSelectionCoordinator? = nil,
        selectionSegment: MarkdownSelectionSegmentDescriptor? = nil
    ) {
        self.init(
            attributedText: Self.bridge(attributedText, defaultFont: font, defaultColor: textColor, linkColor: linkColor),
            font: font,
            textColor: textColor,
            lineSpacing: lineSpacing,
            maximumNumberOfLines: maximumNumberOfLines,
            wrapsLines: wrapsLines,
            linkColor: linkColor,
            textAlignment: textAlignment,
            selfSizingWidthRange: selfSizingWidthRange,
            selectionCoordinator: selectionCoordinator,
            selectionSegment: selectionSegment
        )
    }

    init(
        text: String,
        font: UIFont = .preferredFont(forTextStyle: .body),
        textColor: UIColor = .label,
        lineSpacing: CGFloat = 0,
        maximumNumberOfLines: Int = 0,
        wrapsLines: Bool = true,
        linkColor: UIColor = .link,
        textAlignment: NSTextAlignment = .natural,
        selfSizingWidthRange: ClosedRange<CGFloat>? = nil,
        selectionCoordinator: MarkdownSelectionCoordinator? = nil,
        selectionSegment: MarkdownSelectionSegmentDescriptor? = nil
    ) {
        self.init(
            attributedText: NSAttributedString(
                string: text,
                attributes: [.font: font, .foregroundColor: textColor]
            ),
            font: font,
            textColor: textColor,
            lineSpacing: lineSpacing,
            maximumNumberOfLines: maximumNumberOfLines,
            wrapsLines: wrapsLines,
            linkColor: linkColor,
            textAlignment: textAlignment,
            selfSizingWidthRange: selfSizingWidthRange,
            selectionCoordinator: selectionCoordinator,
            selectionSegment: selectionSegment
        )
    }

    /// Exposed for unit tests so the behavior that matters for the feature is
    /// tested directly instead of being inferred from a SwiftUI modifier.
    static func makeTextView() -> UITextView {
        let textView = PlainSelectableTextView(frame: .zero)
        configureBaseTextView(textView)
        return textView
    }

    @MainActor
    private static func configureBaseTextView(_ textView: UITextView) {
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.setContentHuggingPriority(.required, for: .vertical)
        textView.setContentCompressionResistancePriority(.required, for: .vertical)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            linkColor: linkColor,
            selectionCoordinator: selectionCoordinator,
            selectionSegment: selectionSegment
        )
    }

    func makeUIView(context: Context) -> SelectableTextViewHostView {
        context.coordinator.openURL = context.environment.openURL
        context.coordinator.quoteAction = context.environment.chatQuoteAction
        context.coordinator.pinReplyAction = context.environment.chatPinReplyAction
        let hostView = makeUIViewForTests(
            coordinator: context.coordinator,
            drawsUntilTouched: drawsUntilTouched(in: context.environment)
        )
        hostView.selectionTint = context.environment.textSelectionTint
        hostView.replyMessageID = context.environment.chatQuoteSourceID ?? context.environment.chatPinReplyAction?.messageID
        return hostView
    }

    func updateUIView(_ uiView: SelectableTextViewHostView, context: Context) {
        context.coordinator.openURL = context.environment.openURL
        context.coordinator.quoteAction = context.environment.chatQuoteAction
        context.coordinator.pinReplyAction = context.environment.chatPinReplyAction
        // VoiceOver or Switch Control came on: they read the text view.
        if uiView.canvas != nil, !drawsUntilTouched(in: context.environment) {
            uiView.needsTextView = true
        }
        updateUIViewForTests(uiView, coordinator: context.coordinator)
        uiView.selectionTint = context.environment.textSelectionTint
        uiView.replyMessageID = context.environment.chatQuoteSourceID ?? context.environment.chatPinReplyAction?.messageID
    }

    /// Whether this text is drawn until something needs its text view: on
    /// in a chat, except for VoiceOver and Switch Control, which read the
    /// text view, and for text that doesn't wrap: a code block's tiles
    /// would be as wide as its longest line. A touch mounts it
    /// (SelectableTextViewHostView), and so does a selection made elsewhere
    /// in the same message.
    func drawsUntilTouched(in environment: EnvironmentValues) -> Bool {
        wrapsLines
            && environment.selectableTextDrawsUntilTouched
            && !environment.accessibilityVoiceOverEnabled
            && !environment.accessibilitySwitchControlEnabled
    }

    @MainActor
    static func dismantleUIView(_ uiView: SelectableTextViewHostView, coordinator: Coordinator) {
        uiView.cancelDeferredSelectionRegistration()
        guard let textView = uiView.textView else { return }
        tearDownMountedTextView(in: uiView)
        SelectableTextViewPool.recycle(textView)
    }

    @MainActor
    func makeUIViewForTests(coordinator: Coordinator, drawsUntilTouched: Bool = false) -> SelectableTextViewHostView {
        let hostView: SelectableTextViewHostView
        if drawsUntilTouched {
            hostView = SelectableTextViewHostView(canvas: SelectableTextCanvas())
        } else {
            // The kind of text view this mount needs, made once: a plain one
            // swapped straight for a coordinated one cost two UITextViews per
            // block each time a row scrolled into view.
            let needsCoordinatedTextView = selectionCoordinator != nil && selectionSegment != nil
            hostView = SelectableTextViewHostView(
                textView: makeMountedTextView(needsCoordinatedTextView: needsCoordinatedTextView)
            )
        }
        updateUIViewForTests(hostView, coordinator: coordinator)
        return hostView
    }

    @MainActor
    func updateUIViewForTests(_ uiView: SelectableTextViewHostView, coordinator: Coordinator) {
        TranscriptPerf.note(.selectableTextViewUpdate)
        coordinator.linkColor = linkColor
        coordinator.selectionCoordinator = selectionCoordinator
        coordinator.selectionSegment = selectionSegment

        if let canvas = uiView.canvas {
            // A touch can mount the text view between updates, configured
            // from this view's inputs.
            coordinator.latestView = self
            uiView.coordinator = coordinator
            let presentation = Coordinator.Presentation(view: self)
            if coordinator.canvasPresentation != presentation {
                TranscriptPerf.note(.selectableTextViewTextRebuild)
                canvas.configure(
                    text: styledText(),
                    font: font,
                    linkColor: linkColor,
                    maximumNumberOfLines: maximumNumberOfLines,
                    wrapsLines: wrapsLines
                )
                coordinator.canvasPresentation = presentation
                coordinator.presentationGeneration &+= 1
            }
            // A block that appears while a selection is live mounts at once,
            // so the selection can reach it.
            guard uiView.textView != nil || uiView.needsTextView
                || selectionCoordinator?.hasActiveSelection == true else {
                deferSelectionRegistration(in: uiView, coordinator: coordinator)
                return
            }
        }
        syncMountedTextView(in: uiView, coordinator: coordinator)
    }

    /// Mounts the host's text view if it has none yet, and brings it up to
    /// date with this view's inputs.
    @MainActor
    func syncMountedTextView(in uiView: SelectableTextViewHostView, coordinator: Coordinator) {
        if uiView.textView == nil {
            uiView.cancelDeferredSelectionRegistration()
            let needsCoordinatedTextView = selectionCoordinator != nil && selectionSegment != nil
            uiView.embedTextView(makeMountedTextView(needsCoordinatedTextView: needsCoordinatedTextView))
            coordinator.appliedPresentation = nil
        }

        unregisterMountedTextViewIfNeeded(in: uiView, coordinator: coordinator)

        let needsCoordinatedTextView = selectionCoordinator != nil && selectionSegment != nil
        // Not recycled: the kind only changes when a block gains or loses
        // its selection coordinator, never as rows scroll.
        if uiView.isUsingCoordinatedTextView != needsCoordinatedTextView {
            let replacementTextView = makeMountedTextView(needsCoordinatedTextView: needsCoordinatedTextView)
            replacementTextView.attributedText = uiView.mountedTextView.attributedText
            replacementTextView.selectedRange = uiView.mountedTextView.selectedRange
            uiView.setMountedTextView(replacementTextView)
            // The mounted text view instance changed. The replacement only
            // inherits attributedText/selection — font, colors, line limits,
            // wrapping, container sizing, and link attributes are applied by
            // `configure` alone, so the presentation gate must not skip it:
            // clear the applied presentation (and cached metrics derived
            // from the previous instance) so the gate below configures this
            // fresh view exactly once. Attributed content is still preserved:
            // configure's isEqual guard skips replacement when the copied
            // text already matches, so a selection-only swap does not
            // regenerate content.
            coordinator.appliedPresentation = nil
            coordinator.cachedMeasurement = nil
            coordinator.presentationGeneration &+= 1
        }

        let textView = uiView.mountedTextView
        textView.delegate = coordinator
        configureSelectionBridge(for: textView, coordinator: coordinator)
        // A SwiftUI trait doesn't reach a text view, and a recycled one may
        // have been a heading before.
        if isHeading {
            textView.accessibilityTraits.insert(.header)
        } else if textView.accessibilityTraits.contains(.header) {
            textView.accessibilityTraits.remove(.header)
        }

        // Presentation identity: when every input that materially affects
        // text styling/layout is unchanged, `configure` is a no-op-by-rebuild
        // (styled copy, attribute enumeration, container mutation, intrinsic
        // invalidation) — skip it entirely. Selection registration below is
        // deliberately NOT part of the gate: coordinator/segment changes must
        // keep flowing without forcing text restyling.
        let presentation = Coordinator.Presentation(view: self)
        let presentationIsUnchanged = coordinator.appliedPresentation == presentation
        if !presentationIsUnchanged {
            configure(textView, styledText: uiView.canvas?.text)
            coordinator.appliedPresentation = presentation
            coordinator.presentationGeneration &+= 1
        }

        registerSelectionIfNeeded(for: textView, coordinator: coordinator)
        uiView.mountedSelectionCoordinator = coordinator.selectionCoordinator
        uiView.mountedSelectionSegment = coordinator.selectionSegment
    }

    /// Extracted measurement logic so sizeThatFits and tests share one path.
    /// Applies the same default-font and paragraph-style fill that
    /// configure(_:) uses, so the measurement matches the rendered output.
    func measureNonWrapping() -> CGSize {
        let styledText = NSMutableAttributedString(attributedString: attributedText)
        let fullRange = NSRange(location: 0, length: styledText.length)

        if fullRange.length > 0 {
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = lineSpacing
            applyParagraphStyle(paragraphStyle, to: styledText, in: fullRange)

            styledText.enumerateAttribute(.font, in: fullRange, options: []) { value, subrange, _ in
                if value == nil {
                    styledText.addAttribute(.font, value: font, range: subrange)
                }
            }
        }

        let measured = styledText.boundingRect(
            with: CGSize(width: SelectableTextCanvas.unboundedWidth, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        return CGSize(
            width: max(1, ceil(measured.width)),
            height: max(font.lineHeight, ceil(measured.height))
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SelectableTextViewHostView, context: Context) -> CGSize? {
        // A drawn host measures with its canvas even once its text view is
        // mounted, so mounting never changes its size.
        if let canvas = uiView.canvas {
            // Asked for its ideal width, wrapping text gives its unbroken
            // width, as the pinned text view's intrinsic size did: an HStack
            // sizes a sent bubble to fit its text from this.
            if wrapsLines, selfSizingWidthRange == nil,
               proposal.width == nil || proposal.width == .infinity {
                return canvas.naturalSize()
            }
            return measuredSizeCached(proposalWidth: proposal.width, coordinator: context.coordinator) { width in
                canvas.height(atWidth: width)
            }
        }
        // A mounted text view asked for its ideal width gives its unbroken
        // width too. Without one, an ideal-width bubble (a group room's, or
        // any bubble under VoiceOver) shrank to nothing.
        if wrapsLines, selfSizingWidthRange == nil,
           proposal.width == nil || proposal.width == .infinity {
            // Its own slot: the wrapping measurement that follows in the
            // same layout pass would otherwise evict it every time.
            let coordinator = context.coordinator
            if let cached = coordinator.cachedNaturalSize,
               cached.generation == coordinator.presentationGeneration {
                return cached.size
            }
            let size = Self.naturalSize(of: uiView.mountedTextView)
            coordinator.cachedNaturalSize = Coordinator.CachedMeasurement(
                generation: coordinator.presentationGeneration,
                key: .natural,
                size: size
            )
            return size
        }
        return measuredSizeCached(
            proposalWidth: proposal.width,
            textView: uiView.mountedTextView,
            coordinator: context.coordinator
        )
    }

    /// The text's unbroken size in a mounted text view, insets included,
    /// from one layout so the width never wraps the height it came with.
    @MainActor
    static func naturalSize(of textView: UITextView) -> CGSize {
        TranscriptPerf.note(.textKitMeasurement)
        let measured = textView.sizeThatFits(
            CGSize(width: SelectableTextCanvas.unboundedWidth, height: CGFloat.greatestFiniteMagnitude)
        )
        return CGSize(width: max(1, ceil(measured.width)), height: ceil(measured.height))
    }

    /// Cached measurement entry for the SwiftUI sizing hook: an unchanged
    /// presentation measured at the same effective width returns the cached
    /// CGSize without asking TextKit to lay the text out again. Any change
    /// that can alter geometry bumps `presentationGeneration` in
    /// `updateUIViewForTests`, invalidating the entry; the cache lives on
    /// the coordinator and dies with the mounted view.
    @MainActor
    func measuredSizeCached(
        proposalWidth: CGFloat?,
        textView: UITextView,
        coordinator: Coordinator
    ) -> CGSize? {
        measuredSizeCached(proposalWidth: proposalWidth, coordinator: coordinator) { width in
            Self.measuredWrappingHeight(of: textView, at: width)
        }
    }

    @MainActor
    private func measuredSizeCached(
        proposalWidth: CGFloat?,
        coordinator: Coordinator,
        wrappingHeight: (CGFloat) -> CGFloat
    ) -> CGSize? {
        let key: Coordinator.MeasurementKey
        switch effectiveMeasurementMode(proposalWidth: proposalWidth) {
        case .none:
            return nil
        case .nonWrapping:
            key = .nonWrapping
        case .selfSizing:
            key = .selfSizing
        case .wrapping(let width):
            key = .wrapping(width: width)
        }

        if let cached = coordinator.cachedMeasurement,
           cached.generation == coordinator.presentationGeneration,
           cached.key == key {
            return cached.size
        }
        guard let size = measuredSize(proposalWidth: proposalWidth, wrappingHeight: wrappingHeight) else {
            return nil
        }
        coordinator.cachedMeasurement = Coordinator.CachedMeasurement(
            generation: coordinator.presentationGeneration,
            key: key,
            size: size
        )
        return size
    }

    /// The measurement mode derived from the view's configuration and the
    /// proposal — mirrors the branching in `measuredSize(proposalWidth:textView:)`.
    private enum MeasurementMode {
        case none
        case nonWrapping
        case selfSizing
        case wrapping(width: CGFloat)
    }

    private func effectiveMeasurementMode(proposalWidth: CGFloat?) -> MeasurementMode {
        if !wrapsLines {
            return .nonWrapping
        }
        if selfSizingWidthRange != nil {
            return .selfSizing
        }
        guard let width = proposalWidth, width > 0, width.isFinite else {
            return .none
        }
        return .wrapping(width: width)
    }

    /// Extracted sizing logic so `sizeThatFits` and unit tests share one
    /// path (`UIViewRepresentableContext` cannot be constructed outside
    /// SwiftUI).
    ///
    /// Self-sizing range (table cells): Markdown tables lay out inside a
    /// horizontal ScrollView, where width proposals are nil or transient and
    /// first-pass UIKit bounds are zero — a proposal- or bounds-derived width
    /// produces a different wrapped height on the first pass than in steady
    /// state, which is the intermittent half-line/1–2-line clipping. Instead,
    /// the measurement width is derived deterministically from the content's
    /// ideal width clamped to the table's column policy, so the first pass
    /// and every later pass report the same correct height.
    func measuredSize(proposalWidth: CGFloat?, textView: UITextView) -> CGSize? {
        measuredSize(proposalWidth: proposalWidth) { width in
            Self.measuredWrappingHeight(of: textView, at: width)
        }
    }

    private func measuredSize(proposalWidth: CGFloat?, wrappingHeight: (CGFloat) -> CGFloat) -> CGSize? {
        if !wrapsLines {
            return measureNonWrapping()
        }

        if let range = selfSizingWidthRange {
            let idealWidth = max(1, measureNonWrapping().width)
            let width = min(max(idealWidth, range.lowerBound), range.upperBound)
            return CGSize(width: width, height: wrappingHeight(width))
        }

        guard let width = proposalWidth, width > 0, width.isFinite else { return nil }
        return CGSize(width: width, height: wrappingHeight(width))
    }

    /// Shared measurement path for `sizeThatFits` and unit tests. Delegates
    /// to `UITextView.sizeThatFits` at the target width. On iOS 17+
    /// (TextKit 2) the proposed width drives wrapping independent of the
    /// text container's stored size, so no container mutation is needed.
    static func measuredWrappingHeight(of textView: UITextView, at width: CGFloat) -> CGFloat {
        TranscriptPerf.note(.textKitMeasurement)
        let measured = textView.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        return ceil(measured.height)
    }

    private func applyParagraphStyle(
        _ paragraphStyle: NSParagraphStyle,
        to styledText: NSMutableAttributedString,
        in fullRange: NSRange
    ) {
        guard keepsParagraphStyles else {
            styledText.addAttribute(.paragraphStyle, value: paragraphStyle, range: fullRange)
            return
        }
        styledText.enumerateAttribute(.paragraphStyle, in: fullRange, options: []) { value, subrange, _ in
            if value == nil {
                styledText.addAttribute(.paragraphStyle, value: paragraphStyle, range: subrange)
            }
        }
    }

    private func configure(_ textView: UITextView, styledText precomputed: NSAttributedString? = nil) {
        textView.font = font
        textView.textColor = textColor
        textView.textContainer.widthTracksTextView = wrapsLines
        textView.textContainer.size = wrapsLines
            ? CGSize(width: max(textView.bounds.width, 1), height: CGFloat.greatestFiniteMagnitude)
            : CGSize(width: SelectableTextCanvas.unboundedWidth, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer.maximumNumberOfLines = maximumNumberOfLines
        textView.textContainer.lineBreakMode = maximumNumberOfLines > 0
            ? .byTruncatingTail
            : (wrapsLines ? .byWordWrapping : .byClipping)
        textView.linkTextAttributes = [
            .foregroundColor: linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]

        let styledText = precomputed ?? self.styledText()

        let selectedRange = textView.selectedRange
        if !textView.attributedText.isEqual(to: styledText) {
            TranscriptPerf.note(.selectableTextViewTextRebuild)
            textView.attributedText = styledText
            let selectedLocation = min(selectedRange.location, styledText.length)
            let selectedEnd = min(NSMaxRange(selectedRange), styledText.length)
            textView.selectedRange = NSRange(
                location: selectedLocation,
                length: max(0, selectedEnd - selectedLocation)
            )
        }
        textView.watchInlinePictures()
        textView.invalidateIntrinsicContentSize()
    }

    /// The text as laid out: per-run fonts and colours kept from
    /// `attributedText`, missing ones filled with the defaults, and the
    /// paragraph style applied (see `keepsParagraphStyles`).
    private func styledText() -> NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = lineSpacing
        paragraphStyle.alignment = textAlignment

        // Single-pass styling: preserve per-run font and foregroundColor from
        // attributedText, fill only missing attributes with the configured
        // defaults, then apply paragraph style globally. This replaces the
        // previous double-pass that applied globals then overwrote with runs.
        let styledText = NSMutableAttributedString(attributedString: attributedText)
        let fullRange = NSRange(location: 0, length: styledText.length)

        if fullRange.length > 0 {
            applyParagraphStyle(paragraphStyle, to: styledText, in: fullRange)

            styledText.enumerateAttribute(.font, in: fullRange, options: []) { value, subrange, _ in
                if value == nil {
                    styledText.addAttribute(.font, value: font, range: subrange)
                }
            }
            styledText.enumerateAttribute(.foregroundColor, in: fullRange, options: []) { value, subrange, _ in
                if value == nil {
                    styledText.addAttribute(.foregroundColor, value: textColor, range: subrange)
                }
            }
        }
        return styledText
    }

    /// Until a drawn host mounts its text view, its selection segment waits
    /// in the coordinator, which mounts it as soon as a selection in the
    /// same message becomes visible, so the selection can reach it.
    @MainActor
    private func deferSelectionRegistration(in uiView: SelectableTextViewHostView, coordinator: Coordinator) {
        let segmentID = coordinator.selectionSegment?.id
        if let deferredCoordinator = uiView.deferredSelectionCoordinator,
           deferredCoordinator === coordinator.selectionCoordinator,
           let segmentID, uiView.deferredSelectionSegmentID == segmentID,
           deferredCoordinator.hasDeferredRegistration(segmentID, owner: uiView) {
            return
        }
        uiView.cancelDeferredSelectionRegistration()
        guard let selectionCoordinator = coordinator.selectionCoordinator, let segmentID else { return }
        selectionCoordinator.deferRegistration(segmentID: segmentID, owner: uiView) { [weak uiView] in
            uiView?.mountTextView()
        }
        uiView.deferredSelectionCoordinator = selectionCoordinator
        uiView.deferredSelectionSegmentID = segmentID
    }

    private func registerSelectionIfNeeded(for textView: UITextView, coordinator: Coordinator) {
        guard
            let selectionCoordinator = coordinator.selectionCoordinator,
            let selectionSegment = coordinator.selectionSegment
        else { return }

        selectionCoordinator.register(descriptor: selectionSegment, textView: textView)
    }

    private func unregisterMountedTextViewIfNeeded(in hostView: SelectableTextViewHostView, coordinator: Coordinator) {
        guard
            let selectionCoordinator = hostView.mountedSelectionCoordinator,
            let selectionSegment = hostView.mountedSelectionSegment,
            let textView = hostView.textView
        else { return }

        if selectionCoordinator !== coordinator.selectionCoordinator || selectionSegment != coordinator.selectionSegment {
            selectionCoordinator.unregister(segmentID: selectionSegment.id, textView: textView)
            hostView.mountedSelectionCoordinator = nil
            hostView.mountedSelectionSegment = nil
        }
    }

    private func configureSelectionBridge(for textView: UITextView, coordinator: Coordinator) {
        guard let coordinatedTextView = textView as? MarkdownSelectionTextView else { return }

        coordinatedTextView.selectionCoordinator = coordinator.selectionCoordinator
        coordinatedTextView.selectionSegment = coordinator.selectionSegment
        coordinatedTextView.onTouchBegan = makeTouchHandler(coordinator: coordinator)
    }

    private func makeTouchHandler(coordinator: Coordinator) -> ((MarkdownSelectionTextView, CGPoint) -> Void)? {
        guard coordinator.selectionCoordinator != nil, coordinator.selectionSegment != nil else {
            return nil
        }

        return { [weak selectionCoordinator = coordinator.selectionCoordinator, selectionSegment = coordinator.selectionSegment] coordinatedTextView, localPoint in
            guard
                let selectionCoordinator,
                let selectionSegment
            else { return }
            selectionCoordinator.beginPendingSelection(
                segmentID: selectionSegment.id,
                offset: coordinatedTextView.utf16Offset(for: localPoint),
                windowPoint: coordinatedTextView.windowPoint(forLocalPoint: localPoint) ?? .zero
            )
        }
    }

    @MainActor
    private func makeMountedTextView(needsCoordinatedTextView: Bool) -> UITextView {
        if let reused = SelectableTextViewPool.take(coordinated: needsCoordinatedTextView) {
            return reused
        }
        if needsCoordinatedTextView {
            let textView = MarkdownSelectionTextView(frame: .zero)
            Self.configureBaseTextView(textView)
            return textView
        }
        return Self.makeTextView()
    }

    @MainActor
    private static func tearDownMountedTextView(in hostView: SelectableTextViewHostView) {
        guard let textView = hostView.textView else { return }
        textView.delegate = nil
        if let coordinated = textView as? MarkdownSelectionTextView {
            coordinated.onTouchBegan = nil
            coordinated.selectionCoordinator = nil
            coordinated.selectionSegment = nil
        }
        textView.resignFirstResponder()
        if let selectionCoordinator = hostView.mountedSelectionCoordinator,
           let selectionSegment = hostView.mountedSelectionSegment {
            selectionCoordinator.unregister(segmentID: selectionSegment.id, textView: textView)
        }
        hostView.mountedSelectionCoordinator = nil
        hostView.mountedSelectionSegment = nil
    }

    /// Converts an AttributedString (from Markdown parsing) into an
    /// NSAttributedString with UIKit-compatible font traits. Exposed as
    /// internal so callers can convert without instantiating the full view.
    static func bridge(
        _ value: AttributedString,
        defaultFont: UIFont,
        defaultColor: UIColor,
        linkColor: UIColor
    ) -> NSAttributedString {
        let bridged = NSMutableAttributedString(
            string: String(value.characters),
            attributes: [
                .font: defaultFont,
                .foregroundColor: defaultColor
            ]
        )

        // Web pictures inside a link's words, drawn in the line once the
        // runs' attributes are in (issue 3485).
        var pictures: [InlinePictureRun] = []

        for run in value.runs {
            let range = NSRange(run.range, in: value)
            guard range.length > 0 else { continue }
            // A formula inside a sentence, drawn in the line once the runs'
            // fonts and colors are in (InlineMathMarks, issue 3572).
            if let math = run[InlineMathAttribute.self] {
                bridged.addAttribute(InlineMathMarks.pending, value: math, range: range)
            }
            if let url = run.imageURL, run.link != nil {
                // A formula in the alt text reads as its source (issue 3572).
                let alt = run[InlineMathAttribute.self]?.written ?? String(value[run.range].characters)
                // Alt text with its own styles comes as several runs.
                if let last = pictures.last, last.url == url, NSMaxRange(last.range) == range.location {
                    pictures[pictures.count - 1].range = NSUnionRange(last.range, range)
                    pictures[pictures.count - 1].alt += alt
                } else {
                    pictures.append(InlinePictureRun(range: range, url: url, alt: alt))
                }
            }

            if let intent = run.inlinePresentationIntent {
                var runFont = defaultFont
                if intent.contains(.stronglyEmphasized) {
                    runFont = runFont.withTraits(.traitBold)
                }
                if intent.contains(.emphasized) {
                    runFont = runFont.withTraits(.traitItalic)
                }
                if intent.contains(.code) {
                    runFont = .monospacedSystemFont(ofSize: defaultFont.pointSize, weight: .regular)
                }
                bridged.addAttribute(.font, value: runFont, range: range)
                if intent.contains(.strikethrough) {
                    bridged.addAttribute(
                        .strikethroughStyle,
                        value: NSUnderlineStyle.single.rawValue,
                        range: range
                    )
                }
            }

            if let runColor = run.foregroundColor {
                bridged.addAttribute(.foregroundColor, value: UIColor(runColor), range: range)
            }
            // A reply's text tags (ReplyHTML): a highlight or background,
            // an underline, and sub- and superscript a size down.
            if let background = run[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] {
                bridged.addAttribute(.backgroundColor, value: UIColor(background), range: range)
            }
            if run[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] != nil {
                bridged.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
            if let offset = run[AttributeScopes.SwiftUIAttributes.BaselineOffsetAttribute.self] {
                let font = bridged.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont ?? defaultFont
                bridged.addAttribute(.font, value: font.withSize(font.pointSize * 0.75), range: range)
                bridged.addAttribute(.baselineOffset, value: offset, range: range)
            }
            if let link = run.link {
                // A group room's @mention is linked only to be found here:
                // it shows as a tinted tag, not a tappable link.
                if let kind = GroupRoomMentions.kind(ofLink: link) {
                    let onAccent = linkColor == .white
                    // A bot's tag takes the bot's own color.
                    let tint = onAccent ? nil : GroupRoomMentions.tint(ofLink: link)?.readableColor
                    bridged.addAttribute(
                        .foregroundColor,
                        value: onAccent ? UIColor.white : tint ?? UIColor.conduitAccent,
                        range: range
                    )
                    bridged.addAttribute(
                        .backgroundColor,
                        value: tint?.withAlphaComponent(0.12) ?? Self.mentionWash(kind, onAccent: onAccent),
                        range: range
                    )
                    continue
                }
                // A link to a file on the Hermes host opens in the Folder,
                // as a path the reply names does, not on this device.
                bridged.addAttribute(.link, value: WorkspacePathLinks.url(forLink: link) ?? link, range: range)
                bridged.addAttribute(.foregroundColor, value: linkColor, range: range)
            } else {
                // A file path a reply names opens in the Folder tab (#1389),
                // and a web address in code as any other link.
                let text = String(value[run.range].characters)
                if run.inlinePresentationIntent?.contains(.code) == true {
                    if let url = WorkspacePathLinks.url(forCode: text) ?? CodeWebAddress.url(forCode: text) {
                        bridged.addAttribute(.link, value: url, range: range)
                        bridged.addAttribute(.foregroundColor, value: linkColor, range: range)
                    }
                } else {
                    for found in WorkspacePathLinks.links(inText: text) {
                        let linked = NSRange(location: range.location + found.range.location, length: found.range.length)
                        bridged.addAttribute(.link, value: found.url, range: linked)
                        bridged.addAttribute(.foregroundColor, value: linkColor, range: linked)
                    }
                }
            }
        }
        placeInlinePictures(pictures, in: bridged, defaultFont: defaultFont)
        InlineMathMarks.place(in: bridged, defaultFont: defaultFont, defaultColor: defaultColor)
        return bridged
    }

    /// A web picture inside a link that has words beside it,
    /// `[![T3](…/favicon.png) Open in T3](…)`, becomes an icon the line's
    /// height, part of the link (issue 3485). A link that is only a picture,
    /// a picture outside a link and one that failed to load keep their alt
    /// text, as before.
    /// A picture's alt text in a link, as the parse left it.
    struct InlinePictureRun {
        var range: NSRange
        let url: URL
        var alt: String
    }

    private static func placeInlinePictures(
        _ pictures: [InlinePictureRun],
        in bridged: NSMutableAttributedString,
        defaultFont: UIFont
    ) {
        guard !pictures.isEmpty else { return }
        let whole = NSRange(location: 0, length: bridged.length)
        let text = String(bridged.string) as NSString
        let standIn = String(InlinePictureMarks.emptyAlt)
        // Decided on the text as made, then changed from the end, so no
        // range moves before it's used: each picture becomes its icon, or
        // loses the stand-in an empty alt text had to draw in.
        var changes: [(range: NSRange, replacement: NSAttributedString)] = []
        for picture in pictures {
            var icon: InlineTextPicture?
            // A group room's mention is no link here.
            if InlineTextPictures.canDraw(picture.url),
               bridged.attribute(.link, at: picture.range.location, effectiveRange: nil) != nil {
                var linkRange = NSRange()
                _ = bridged.attribute(.link, at: picture.range.location, longestEffectiveRange: &linkRange, in: whole)
                // The link's words: its text without any picture in it, one
                // that can't draw included.
                var words = ""
                var cursor = linkRange.location
                for other in pictures where NSLocationInRange(other.range.location, linkRange) {
                    if other.range.location > cursor {
                        words += text.substring(with: NSRange(location: cursor, length: other.range.location - cursor))
                    }
                    cursor = max(cursor, NSMaxRange(other.range))
                }
                if cursor < NSMaxRange(linkRange) {
                    words += text.substring(with: NSRange(location: cursor, length: NSMaxRange(linkRange) - cursor))
                }
                if !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let font = bridged.attribute(.font, at: picture.range.location, effectiveRange: nil) as? UIFont ?? defaultFont
                    icon = InlineTextPicture(url: picture.url, altText: picture.alt.replacingOccurrences(of: standIn, with: ""), font: font)
                }
            }
            if let icon {
                var attributes = bridged.attributes(at: picture.range.location, effectiveRange: nil)
                // A formula in the alt text goes with it: the icon draws.
                attributes[InlineMathMarks.pending] = nil
                attributes[.attachment] = icon
                changes.append((picture.range, NSAttributedString(string: "\u{FFFC}", attributes: attributes)))
            } else if picture.alt == standIn {
                changes.append((picture.range, NSAttributedString()))
            }
        }
        for change in changes.reversed() {
            bridged.replaceCharacters(in: change.range, with: change.replacement)
        }
    }

    private static let accentMentionWash = UIColor { traits in
        UIColor.conduitAccent.resolvedColor(with: traits).withAlphaComponent(0.10)
    }

    /// The wash behind a mention: the kinds differ (a member, everyone, the
    /// user), except on the accent bubble, where every mention is white.
    private static func mentionWash(_ kind: GroupRoomMentions.Kind, onAccent: Bool) -> UIColor {
        if onAccent { return UIColor.white.withAlphaComponent(0.22) }
        switch kind {
        case .agent: return accentMentionWash
        case .broadcast: return UIColor.orange.withAlphaComponent(0.10)
        case .human: return UIColor.yellow.withAlphaComponent(0.12)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        /// Every input that materially affects text presentation. When an
        /// incoming update's presentation equals the applied one, text
        /// configuration is skipped. `NSAttributedString` equality is
        /// content equality, so a stable object from the Markdown render
        /// cache compares equal cheaply while a genuinely changed value
        /// correctly invalidates.
        struct Presentation: Equatable {
            let attributedText: NSAttributedString
            let font: UIFont
            let textColor: UIColor
            let lineSpacing: CGFloat
            let maximumNumberOfLines: Int
            let wrapsLines: Bool
            let linkColor: UIColor
            let textAlignment: NSTextAlignment
            let selfSizingWidthRange: ClosedRange<CGFloat>?
            let keepsParagraphStyles: Bool

            init(view: SelectableTextView) {
                self.attributedText = view.attributedText
                self.font = view.font
                self.textColor = view.textColor
                self.lineSpacing = view.lineSpacing
                self.maximumNumberOfLines = view.maximumNumberOfLines
                self.wrapsLines = view.wrapsLines
                self.linkColor = view.linkColor
                self.textAlignment = view.textAlignment
                self.selfSizingWidthRange = view.selfSizingWidthRange
                self.keepsParagraphStyles = view.keepsParagraphStyles
            }
        }

        /// Identifies the effective measurement inputs for the sizing cache.
        /// The presentation generation (bumped whenever styling is applied or
        /// the mounted text view is swapped) covers content/font/spacing/
        /// alignment/limits; the key covers the width regime.
        enum MeasurementKey: Equatable {
            case nonWrapping
            case selfSizing
            case wrapping(width: CGFloat)
            case natural
        }

        struct CachedMeasurement {
            let generation: UInt64
            let key: MeasurementKey
            let size: CGSize
        }

        var linkColor: UIColor
        weak var selectionCoordinator: MarkdownSelectionCoordinator?
        var selectionSegment: MarkdownSelectionSegmentDescriptor?

        var appliedPresentation: Presentation?
        /// What a drawn host's canvas shows, which runs ahead of
        /// `appliedPresentation` (the mounted text view's) until a touch
        /// mounts the text view.
        var canvasPresentation: Presentation?
        /// The latest inputs, for a text view mounted between updates.
        var latestView: SelectableTextView?
        var presentationGeneration: UInt64 = 0
        /// One-entry measurement cache scoped to the current presentation
        /// generation. Invalidated by any generation bump; lives and dies
        /// with the coordinator (i.e. the mounted view).
        var cachedMeasurement: CachedMeasurement?
        /// A mounted view's unbroken size, kept apart from the wrapping
        /// measurement asked for in the same layout pass.
        var cachedNaturalSize: CachedMeasurement?
        /// The environment's link opener, so in-app links (a voice call's
        /// job link) open inside Conduit; others fall through to the system.
        var openURL: OpenURLAction?
        /// Set inside a chat: the selection menu then offers Quote (#385).
        var quoteAction: ChatQuoteAction?
        /// Set on a reply that can be pinned: the menu then offers Pin for
        /// the selected passage and Pin reply after Quote (#918, #1147).
        var pinReplyAction: ChatPinReplyAction?

        init(
            linkColor: UIColor,
            selectionCoordinator: MarkdownSelectionCoordinator?,
            selectionSegment: MarkdownSelectionSegmentDescriptor?
        ) {
            self.linkColor = linkColor
            self.selectionCoordinator = selectionCoordinator
            self.selectionSegment = selectionSegment
        }

        @MainActor
        func mountTextView(in hostView: SelectableTextViewHostView) {
            latestView?.syncMountedTextView(in: hostView, coordinator: self)
        }

        // NOTE: the selection menu is only extended, never replaced, and only
        // inside a chat. `menuConfigurationFor` is for text items (links,
        // attachments), not the selection menu; `editMenuForTextIn` below is
        // the selection one. Cross-block selections dismiss the owner's first
        // responder (see MarkdownSelectionCoordinator), so they never present
        // the system menu at all: Copy and Quote go through the
        // coordinator-owned pill, while within-block selections keep the
        // native menu.

        /// Inside a chat, the native selection menu gains Quote right after
        /// the standard edit group (Copy), which puts the selection in the
        /// composer as a `>` quote (#385), and on a reply that can be pinned,
        /// Pin for the selected passage and Pin reply after it (#918, #1147).
        /// Elsewhere the default menu shows.
        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0 else { return nil }
            var added: [UIMenuElement] = []
            if let quoteAction, quoteAction.isAvailable {
                added.append(UIAction(
                    title: AppLocalization.string("Quote", table: .chat),
                    image: UIImage(systemName: "text.quote")
                ) { [weak textView] _ in
                    guard let textView else { return }
                    // The selection as it is now, should the text have changed
                    // under the open menu.
                    let current = textView.selectedRange
                    Self.quoteSelection(in: textView, range: current.length > 0 ? current : range, with: quoteAction)
                })
            }
            // Pin takes the selected passage and Pin reply the whole reply
            // (#1147); both live here, not in the reply's action row.
            if let pinReplyAction {
                let selected = Self.selectedText(in: textView, range: range)
                if selected.contains(where: { !$0.isWhitespace }) {
                    let isPinned = pinReplyAction.isPinned(passage: selected)
                    added.append(UIAction(
                        title: AppLocalization.string(isPinned ? "Unpin" : "Pin"),
                        image: UIImage(systemName: isPinned ? "pin.slash" : "pin")
                    ) { [weak textView] _ in
                        guard let textView else { return }
                        // The selection as it is now, should it have changed
                        // under the open menu.
                        let current = textView.selectedRange
                        let passage = current.length > 0
                            ? Self.selectedText(in: textView, range: current)
                            : selected
                        Self.dismissSelection(in: textView)
                        pinReplyAction.togglePassage(passage)
                    })
                }
                let replyPinned = pinReplyAction.isPinned
                added.append(UIAction(
                    title: AppLocalization.string(replyPinned ? "Unpin reply" : "Pin reply"),
                    image: UIImage(systemName: replyPinned ? "pin.slash.fill" : "pin.fill")
                ) { [weak textView] _ in
                    if let textView { Self.dismissSelection(in: textView) }
                    pinReplyAction()
                })
            }
            guard !added.isEmpty else { return nil }
            return UIMenu(children: Self.editMenuElements(suggestedActions, adding: added))
        }

        static func editMenuElements(_ suggestedActions: [UIMenuElement], adding added: [UIMenuElement]) -> [UIMenuElement] {
            var elements = suggestedActions
            let standardEdit = elements.firstIndex { ($0 as? UIMenu)?.identifier == .standardEdit }
            elements.insert(contentsOf: added, at: standardEdit.map { $0 + 1 } ?? 0)
            return elements
        }

        /// Clears the selection, which dismisses the menu.
        @MainActor
        static func dismissSelection(in textView: UITextView) {
            (textView as? MarkdownSelectionTextView)?.selectionCoordinator?.clearSelection()
            textView.selectedRange = NSRange(location: textView.selectedRange.location, length: 0)
            textView.resignFirstResponder()
        }

        /// The selected text as Copy would take it: all of a selection
        /// spanning blocks.
        @MainActor
        static func selectedText(in textView: UITextView, range: NSRange) -> String {
            let fullText = textView.attributedText ?? NSAttributedString()
            let clamped = NSIntersectionRange(range, NSRange(location: 0, length: fullText.length))
            return (textView as? MarkdownSelectionTextView)?.coordinatedCopiedAttributedText()?.string
                ?? MarkdownProseRun.copyableText(fullText.attributedSubstring(from: clamped)).string
        }

        /// Hands the selected text to the composer and clears the selection,
        /// which dismisses the menu. A selection spanning blocks quotes all
        /// of it, matching what Copy would take. Whitespace alone has nothing
        /// to quote, so the selection then stays as it was, as on the pill.
        @MainActor
        static func quoteSelection(in textView: UITextView, range: NSRange, with quoteAction: ChatQuoteAction) {
            let fullText = textView.attributedText ?? NSAttributedString()
            let clamped = NSIntersectionRange(range, NSRange(location: 0, length: fullText.length))
            let selected = selectedText(in: textView, range: range)
            guard selected.contains(where: { !$0.isWhitespace }) else { return }
            (textView as? MarkdownSelectionTextView)?.selectionCoordinator?.clearSelection()
            textView.selectedRange = NSRange(location: clamped.location, length: 0)
            textView.resignFirstResponder()
            // The reply it was selected in, where the passage is marked.
            let host = textView.superview as? SelectableTextViewHostView
            let messageID = (textView.delegate as? SelectableTextView.Coordinator)?.pinReplyAction?.messageID
                ?? host?.replyMessageID
            // Which of the block's places it was selected at, so its mark
            // goes there rather than to the first (issue 4524).
            let occurrence = host?.quoteOccurrence(of: selected, at: clamped.location)
            quoteAction(selected, inMessage: messageID, occurrence: occurrence)
        }

        // shouldInteractWith is formally deprecated in iOS 17 in favor of
        // textView(_:primaryActionFor:defaultAction:) and
        // textView(_:menuConfigurationFor:defaultMenu:), but those are only
        // available on iOS 17+. This delegate method still works on every
        // system Conduit runs on, so we keep it and gate behavior on the
        // interaction type:
        //   .invokeDefaultAction → open the URL ourselves
        //   .preview / .presentActions → let UIKit show its context menu/preview
        @available(iOS, deprecated: 17.0)
        func textView(
            _ textView: UITextView,
            shouldInteractWith url: URL,
            in characterRange: NSRange,
            interaction: UITextItemInteraction
        ) -> Bool {
            switch interaction {
            case .invokeDefaultAction:
                if let openURL {
                    openURL(url)
                } else {
                    UIApplication.shared.open(url)
                }
                return false
            case .preview, .presentActions:
                return true
            @unknown default:
                return true
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            (textView as? MarkdownSelectionTextView)?.keepWordUnderTouchDown()
            ChatTextSelection.note(textView)
            guard
                let selectionCoordinator,
                let selectionSegment,
                !selectionCoordinator.isApplyingNativeSelectionRanges,
                let textRange = textView.selectedTextRange
            else { return }

            let startOffset = textView.offset(from: textView.beginningOfDocument, to: textRange.start)
            let endOffset = textView.offset(from: textView.beginningOfDocument, to: textRange.end)
            let startWindowPoint = windowPoint(for: textRange.start, in: textView)
            let endWindowPoint = windowPoint(for: textRange.end, in: textView)

            let selectedRange: NSRange
            let lowerWindowPoint: CGPoint
            let upperWindowPoint: CGPoint
            if startOffset <= endOffset {
                selectedRange = NSRange(location: startOffset, length: endOffset - startOffset)
                lowerWindowPoint = startWindowPoint
                upperWindowPoint = endWindowPoint
            } else {
                selectedRange = NSRange(location: endOffset, length: startOffset - endOffset)
                lowerWindowPoint = endWindowPoint
                upperWindowPoint = startWindowPoint
            }

            selectionCoordinator.updateNativeSelection(
                segmentID: selectionSegment.id,
                selectedRange: selectedRange,
                lowerWindowPoint: lowerWindowPoint,
                upperWindowPoint: upperWindowPoint
            )
        }

        private func windowPoint(for position: UITextPosition, in textView: UITextView) -> CGPoint {
            let caretRect = textView.caretRect(for: position)
            let caretPoint = CGPoint(x: caretRect.midX, y: caretRect.midY)
            return (textView as? MarkdownSelectionTextView)?.windowPoint(forLocalPoint: caretPoint)
                ?? textView.window.map { textView.convert(caretPoint, to: $0) }
                ?? .zero
        }
    }
}

/// Whether text in a chat is selected right now, so a swipe that would
/// leave the chat waits while one is showing: dragging a selection's handle
/// toward the trailing edge read as the swipe home from anywhere, and the
/// Bot Chat closed under the finger (issue 1948). A selection inside one
/// text view shows while that view is first responder; one across blocks,
/// which the coordinator draws itself, while its coordinator holds it.
/// Only the key window's count, the one being swiped: a selection left in
/// another of an iPad's windows doesn't hold this one's swipe.
@MainActor
enum ChatTextSelection {
    /// The text views whose last selection change left text selected,
    /// held weakly; each is checked again when asked, since a range set in
    /// code doesn't tell the delegate.
    private static let selecting = NSHashTable<UITextView>.weakObjects()

    static func note(_ textView: UITextView) {
        if textView.selectedRange.length > 0 {
            selecting.add(textView)
        } else {
            selecting.remove(textView)
        }
    }

    static var isShowing: Bool {
        if MarkdownSelectionCoordinator.activeCoordinator?.showsSelectionInKeyWindow == true { return true }
        return selecting.allObjects.contains(where: showsSelection)
    }

    static func showsSelection(_ textView: UITextView) -> Bool {
        textView.window?.isKeyWindow == true && textView.isFirstResponder && textView.selectedRange.length > 0
    }

    /// How long after the finger lands a new selection still counts as
    /// that touch's: a long press, a double tap, with room to spare.
    static let touchDownWordWindow: TimeInterval = 2

    /// The word to select instead of `selected`, or nil to keep it: only a
    /// selection that is one whole word, without the touched character,
    /// gives way, and only to the word holding that character.
    static func wordUnderTouchDown(selected: NSRange, touched: Int, word: (Int) -> NSRange?) -> NSRange? {
        guard selected.length > 0, !NSLocationInRange(touched, selected),
              word(selected.location) == selected,
              let touchedWord = word(touched), touchedWord.length > 0
        else { return nil }
        return touchedWord
    }
}

/// The text view of a block without a selection coordinator: Copy gives a
/// picture drawn in a link's words as its alt text, as the coordinated view
/// does (InlineTextPicture), where UIKit would copy its attachment character.
final class PlainSelectableTextView: UITextView {
    override func copy(_ sender: Any?) {
        guard let copied = MarkdownProseRun.copiedSelection(in: self) else {
            super.copy(sender)
            return
        }
        UIPasteboard.general.string = copied.string
    }
}

private final class MarkdownSelectionTextView: UITextView {
    var onTouchBegan: ((MarkdownSelectionTextView, CGPoint) -> Void)?
    weak var selectionCoordinator: MarkdownSelectionCoordinator?
    var selectionSegment: MarkdownSelectionSegmentDescriptor?

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        addGestureRecognizer(MarkdownSelectionObserverGestureRecognizer(observedTextView: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first {
            noteTouchDown(touch)
            onTouchBegan?(self, touch.location(in: self))
        }
        super.touchesBegan(touches, with: event)
    }

    /// The character a finger landed on, read as it landed, for the word a
    /// long press or double tap then selects (issue 3378). UIKit picks
    /// that word only once the press is recognized, by then against a
    /// layout that may have moved: with the keyboard up, the text view
    /// taking the selection closes it and the transcript shifts under the
    /// finger, so the word that ended up there was selected instead.
    private var touchDown: (touch: ObjectIdentifier, character: Int, time: TimeInterval)?

    private func noteTouchDown(_ touch: UITouch) {
        // The selection gesture delivers a touch it takes over a second
        // time; where it is by then isn't where it landed.
        guard touchDown?.touch != ObjectIdentifier(touch) else { return }
        // A touch on a selection already showing (its handles, its menu)
        // adjusts that one: only a touch that can start a selection counts.
        guard !ChatTextSelection.showsSelection(self) else {
            touchDown = nil
            return
        }
        touchDown = characterIndex(at: touch.location(in: self)).map {
            (touch: ObjectIdentifier(touch), character: $0, time: touch.timestamp)
        }
    }

    /// The first selection after a finger landed, one word that isn't the
    /// one under it, becomes that word. Once per touch, so dragging a
    /// handle afterwards is the user's.
    func keepWordUnderTouchDown() {
        guard selectedRange.length > 0, let touchDown,
              selectionCoordinator?.isApplyingNativeSelectionRanges != true
        else { return }
        self.touchDown = nil
        guard ProcessInfo.processInfo.systemUptime - touchDown.time < ChatTextSelection.touchDownWordWindow,
              let word = ChatTextSelection.wordUnderTouchDown(
                selected: selectedRange,
                touched: touchDown.character,
                word: { [weak self] in self?.wordRange(enclosing: $0) }
              )
        else { return }
        selectedRange = word
    }

    /// The word holding the character at `index`, or nil off a word
    /// (spaces, punctuation).
    func wordRange(enclosing index: Int) -> NSRange? {
        guard
            index >= 0, index < textStorage.length,
            let position = position(from: beginningOfDocument, offset: index),
            let range = tokenizer.rangeEnclosingPosition(
                position,
                with: .word,
                inDirection: UITextDirection(rawValue: UITextStorageDirection.forward.rawValue)
            )
        else { return nil }
        let location = offset(from: beginningOfDocument, to: range.start)
        return NSRange(location: location, length: offset(from: range.start, to: range.end))
    }

    /// The character drawn under `localPoint`, or nil between lines, past
    /// a line's end or off the text. Through UITextInput's geometry, never
    /// the layoutManager: asking for that moves the view to TextKit 1, and
    /// the pool no longer reuses it (every touch would cost a view).
    func characterIndex(at localPoint: CGPoint) -> Int? {
        guard textStorage.length > 0,
              let range = characterRange(at: localPoint),
              !range.isEmpty,
              firstRect(for: range).contains(localPoint)
        else { return nil }
        return offset(from: beginningOfDocument, to: range.start)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        selectionCoordinator?.cancelPendingSelection()
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        selectionCoordinator?.cancelPendingSelection()
        super.touchesCancelled(touches, with: event)
    }

    /// VoiceOver pins the whole reply from an action on its text (#918),
    /// named for the reply as it is now.
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            var actions = super.accessibilityCustomActions ?? []
            if let pin = (delegate as? SelectableTextView.Coordinator)?.pinReplyAction {
                actions.append(UIAccessibilityCustomAction(
                    name: AppLocalization.string(pin.isPinned ? "Unpin reply" : "Pin reply")
                ) { _ in
                    pin()
                    return true
                })
            }
            return actions.isEmpty ? nil : actions
        }
        set { super.accessibilityCustomActions = newValue }
    }

    override func copy(_ sender: Any?) {
        guard let copied = coordinatedCopiedAttributedText() ?? MarkdownProseRun.copiedSelection(in: self) else {
            super.copy(sender)
            return
        }

        // String-only, matching the copy paths proven to paste cross-app;
        // pairing the write with an RTF item made external paste targets
        // come up empty even though in-app reads showed the text.
        UIPasteboard.general.string = copied.string
    }

    func simulateTouchBeganForTesting(_ localPoint: CGPoint) {
        onTouchBegan?(self, localPoint)
    }

    /// A finger landing on `character` now, as `noteTouchDown` reads one.
    func simulateTouchDownForTesting(character: Int) {
        touchDown = (touch: ObjectIdentifier(self), character: character, time: ProcessInfo.processInfo.systemUptime)
    }

    /// Clears what a touch in progress left behind, before the pool hands
    /// this view to another block.
    func prepareForReuse() {
        touchDown = nil
        gestureRecognizers?
            .compactMap { $0 as? MarkdownSelectionObserverGestureRecognizer }
            .forEach { $0.prepareForReuse() }
    }

    func coordinatedCopiedAttributedText() -> NSAttributedString? {
        guard
            let selectionCoordinator,
            selectionCoordinator.drawsSelectionChrome
        else { return nil }

        let copied = selectionCoordinator.copiedAttributedTextForActiveSelection()
        return copied.length > 0 ? copied : nil
    }

    func utf16Offset(for localPoint: CGPoint) -> Int {
        guard let position = closestPosition(to: localPoint) else {
            return selectedRange.location
        }
        return offset(from: beginningOfDocument, to: position)
    }

    func windowPoint(forLocalPoint localPoint: CGPoint) -> CGPoint? {
        guard let window else { return nil }
        return convert(localPoint, to: window)
    }

    var selectionObserverForTesting: MarkdownSelectionObserverGestureRecognizer? {
        gestureRecognizers?.compactMap { $0 as? MarkdownSelectionObserverGestureRecognizer }.first
    }
}

/// Tracks the finger during a native text-selection drag without ever
/// recognizing, so UITextView's private selection gesture and the enclosing
/// scroll views keep their exact stock behavior. A recognizer that stays
/// `.possible` while a finger is down, always allows simultaneous
/// recognition, and never cancels touches can't be failed or excluded by
/// those gestures — yet it
/// still receives the full touch stream, which is the piece every earlier
/// cross-block attempt was missing (SwiftUI gestures fought the ScrollView,
/// a coexisting pan was unpredictably failed by the private gesture, and
/// view-level touchesMoved was starved). While the coordinator reports an
/// active selection drag, each move is forwarded as a window point and the
/// coordinator resolves it against every registered block/cell text view,
/// extending the selection across them.
///
/// Once the last finger lifts it fails, as InteractionIdleTouchRecognizer
/// does. UIKit resets the gestures a touch went through only when every one
/// of them has finished, so one left `.possible` held the chat's scroll and
/// the swipe back in their ended or failed states: after a flick from the
/// screen's left edge over a code box or a table, the chat stopped
/// scrolling until it was opened again (issue 1687).
final class MarkdownSelectionObserverGestureRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var observedTextView: MarkdownSelectionTextView?
    /// Set when a touch begins on this text view's existing selection or its
    /// handles (e.g. dragging a native handle out of the block): the gesture
    /// flag is already false by then, so the touch itself arms the observer
    /// for the drag that follows.
    private var isDrivingSelectionTouch = false

    fileprivate init(observedTextView: MarkdownSelectionTextView) {
        self.observedTextView = observedTextView
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard
            let coordinator = observedTextView?.selectionCoordinator,
            let segment = observedTextView?.selectionSegment,
            coordinator.hasActiveSelection,
            coordinator.nativeSelectionOwnerSegmentID == segment.id
        else { return }
        isDrivingSelectionTouch = true
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let touch = touches.first, let window = observedTextView?.window else { return }
        handleMove(toWindowPoint: touch.location(in: window))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        handleTouchEnd()
        failIfLastTouch(touches, event: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        handleTouchEnd()
        failIfLastTouch(touches, event: event)
    }

    /// Fails once every finger has lifted, which resets it, and every
    /// gesture the touch went through, for the next touch.
    private func failIfLastTouch(_ touches: Set<UITouch>, event: UIEvent) {
        guard !UIGestureRecognizer.fingerStillDown(besides: touches, among: event.touches(for: self) ?? []) else { return }
        state = .failed
    }

    func handleMove(toWindowPoint windowPoint: CGPoint) {
        guard
            let coordinator = observedTextView?.selectionCoordinator,
            coordinator.hasActiveSelection,
            coordinator.isSelectionGestureActive || isDrivingSelectionTouch
        else { return }
        coordinator.updateSelection(windowPoint: windowPoint)
    }

    fileprivate func prepareForReuse() {
        isDrivingSelectionTouch = false
    }

    func handleTouchEnd() {
        let wasDriving = isDrivingSelectionTouch
        isDrivingSelectionTouch = false
        guard
            let coordinator = observedTextView?.selectionCoordinator,
            coordinator.isSelectionGestureActive || wasDriving
        else { return }
        coordinator.endSelection()
    }
}

/// Text views whose rows scrolled out of view, kept for the rows that
/// scroll in next. Making a UITextView is the larger part of what a Markdown
/// block costs to mount, and a chat takes rows down and builds them again
/// all the time it scrolls. Only the empty view is kept: teardown clears its
/// delegate and coordinator, and recycling drops its text and selection,
/// so a reused view starts out like a new one.
@MainActor
enum SelectableTextViewPool {
    /// Rows leave at one end as they enter at the other, so the pool only
    /// has to cover a burst, such as a jump to the latest message.
    static let capacity = 32
    private static var plain: [UITextView] = []
    private static var coordinated: [UITextView] = []
    /// Emptied on a memory warning, and in the background, where no chat
    /// scrolls.
    private static let drainObservers = [
        UIApplication.didReceiveMemoryWarningNotification,
        UIApplication.didEnterBackgroundNotification,
    ].map { name in
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
            // Delivered on the main queue.
            MainActor.assumeIsolated { SelectableTextViewPool.removeAll() }
        }
    }

    static func take(coordinated wantsCoordinated: Bool) -> UITextView? {
        _ = drainObservers
        return wantsCoordinated ? coordinated.popLast() : plain.popLast()
    }

    /// Call after `tearDownMountedTextView`, which clears the delegate,
    /// the coordinator and the selection registration.
    static func recycle(_ textView: UITextView) {
        assert(
            textView.delegate == nil && (textView as? MarkdownSelectionTextView)?.onTouchBegan == nil,
            "recycle after tearDownMountedTextView"
        )
        _ = drainObservers
        // Pooled twice, one view would be handed to two blocks.
        guard !plain.contains(where: { $0 === textView }),
              !coordinated.contains(where: { $0 === textView })
        else { return }
        textView.removeFromSuperview()
        // The selection overlay's layoutManager calls move a text view to
        // TextKit 1, which lays text out a little differently from the
        // drawing a chat mounts text views over (SelectableTextCanvas).
        guard textView.textLayoutManager != nil else { return }
        textView.attributedText = NSAttributedString()
        // Stops watching its last text's pictures while it waits in the pool.
        textView.watchInlinePictures()
        textView.selectedRange = NSRange(location: 0, length: 0)
        if let coordinatedTextView = textView as? MarkdownSelectionTextView {
            coordinatedTextView.prepareForReuse()
            if coordinated.count < capacity { coordinated.append(textView) }
        } else if plain.count < capacity {
            plain.append(textView)
        }
    }

    static func removeAll() {
        plain.removeAll()
        coordinated.removeAll()
    }
}

final class SelectableTextViewHostView: UIView {
    /// Draws the text while the host has no text view: only hosts made to
    /// draw until touched have one (`SelectableTextView.drawsUntilTouched`).
    let canvas: SelectableTextCanvas?
    private(set) var textView: UITextView?
    /// Set on a drawn host, which mounts its text view through it. Held
    /// strongly: nothing it holds leads back here.
    var coordinator: SelectableTextView.Coordinator?
    /// Mount the text view at the next update, whatever touches it.
    var needsTextView = false
    weak var mountedSelectionCoordinator: MarkdownSelectionCoordinator?
    var mountedSelectionSegment: MarkdownSelectionSegmentDescriptor?
    /// Where a drawn host's segment waits for its text view.
    weak var deferredSelectionCoordinator: MarkdownSelectionCoordinator?
    var deferredSelectionSegmentID: String?

    /// The tint the text view draws its selection in; nil inherits the
    /// accent. A pooled text view may arrive tinted by its last mount, so
    /// every mounted view gets this value.
    var selectionTint: UIColor? {
        didSet {
            // The tint is a shared static colour, so equality is identity.
            guard selectionTint != oldValue else { return }
            // A drawn host's text view takes it when it mounts.
            textView?.tintColor = selectionTint
        }
    }

    /// The reply or scheduled report this text belongs to, for quote marks.
    /// Replies also use it to flash a pinned passage on a jump (#1147).
    var replyMessageID: String? {
        didSet {
            guard replyMessageID != oldValue else { return }
            guard replyMessageID != nil else {
                // Reused for text that isn't a reply: no marks of another's.
                refreshQuoteMarks()
                return
            }
            PinnedPassageFlasher.register(self)
            ComposerQuoteMarks.register(self)
        }
    }

    /// The quote marks drawn over this block's words (ComposerQuoteMarks).
    var quoteMarkViews: [UIView] = []
    /// The words' key when its quote marks were last drawn: once it
    /// changes, the reply's other blocks draw theirs again, as a quote
    /// selected here may be theirs to mark now (ComposerQuoteMarks).
    var quoteMarksBlockKey: String?
    private var quoteMarksLaidOutSize: CGSize = .zero

    init(textView: UITextView) {
        self.canvas = nil
        self.textView = textView
        super.init(frame: .zero)
        textView.tintColor = nil
        embedMountedTextView()
    }

    init(canvas: SelectableTextCanvas) {
        self.canvas = canvas
        self.textView = nil
        super.init(frame: .zero)
        addSubview(canvas)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The text view, mounted first if the host only drew its text so far.
    var mountedTextView: UITextView {
        textView ?? mountTextView()
    }

    var isUsingCoordinatedTextView: Bool {
        textView is MarkdownSelectionTextView
    }

    /// The text shown, without mounting a text view to read it.
    var displayedText: String {
        textView?.text ?? canvas?.text.string ?? ""
    }

    /// The same with its attributes: the pictures drawn in its lines.
    var displayedAttributedText: NSAttributedString {
        textView?.attributedText ?? canvas?.text ?? NSAttributedString()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        canvas?.frame = bounds
        if bounds.size != quoteMarksLaidOutSize {
            quoteMarksLaidOutSize = bounds.size
            quoteMarksNeedLayout()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { quoteMarksNeedLayout() }
        // The reply's other blocks mark a quote selected in this one only
        // while it's off screen: they draw again as it comes and goes
        // (#4660's review).
        if let replyMessageID, !ComposerQuoteMarks.marks(inMessage: replyMessageID).isEmpty {
            ComposerQuoteMarks.refreshBlocks(inMessage: replyMessageID, except: self)
        }
    }

    /// Assistive technology gets the text view, whose links are targets:
    /// Voice Control and Full Keyboard Access can't be detected, so a drawn
    /// host mounts its text view, laid out as for a touch, when one asks for
    /// its elements.
    override var accessibilityElements: [Any]? {
        get {
            guard canvas != nil else { return super.accessibilityElements }
            return [mountTextViewForTouch()]
        }
        set { super.accessibilityElements = newValue }
    }

    /// A touch gets the real text view, mounted in place of the drawing as
    /// the touch begins: links, selection, menus and drags then behave
    /// exactly as they always have. Scrolling stays cheap, as the finger is
    /// still. The new text view is laid out before the touch is routed:
    /// mounted but not laid out, it let the tap that mounted it go by
    /// without opening the link under the finger, so a link in an answer
    /// opened only on a second tap.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if textView == nil, canvas != nil, event?.type == .touches,
           isUserInteractionEnabled, !isHidden, alpha > 0.01,
           self.point(inside: point, with: event) {
            mountTextViewForTouch()
        }
        return super.hitTest(point, with: event)
    }

    /// Mounts the text view for a touch that is starting, laid out so the
    /// touch finds the link or the text under it.
    @discardableResult
    func mountTextViewForTouch() -> UITextView {
        let mounted = mountTextView()
        layoutIfNeeded()
        mounted.layoutIfNeeded()
        return mounted
    }

    @discardableResult
    func mountTextView() -> UITextView {
        if let textView { return textView }
        coordinator?.mountTextView(in: self)
        if let textView { return textView }
        // Made outside SwiftUI, with no inputs to configure from.
        let fallback = SelectableTextView.makeTextView()
        fallback.attributedText = canvas?.text ?? NSAttributedString()
        fallback.watchInlinePictures()
        embedTextView(fallback)
        return fallback
    }

    /// Mounts a drawn host's text view in place of its canvas. The text
    /// view lays out and draws in the commit that hides the canvas, and
    /// the two draw the same glyphs in the same places, so nothing on
    /// screen changes; left showing, the canvas would draw every glyph
    /// twice and thicken the text.
    func embedTextView(_ textView: UITextView) {
        guard self.textView == nil else { return }
        self.textView = textView
        textView.tintColor = selectionTint
        embedMountedTextView()
        textView.frame = bounds
        canvas?.isHidden = true
    }

    func cancelDeferredSelectionRegistration() {
        if let coordinator = deferredSelectionCoordinator, let segmentID = deferredSelectionSegmentID {
            coordinator.cancelDeferredRegistration(segmentID: segmentID, owner: self)
        }
        deferredSelectionCoordinator = nil
        deferredSelectionSegmentID = nil
    }

    func setMountedTextView(_ textView: UITextView) {
        guard self.textView !== textView else { return }
        self.textView?.removeFromSuperview()
        self.textView = textView
        textView.tintColor = selectionTint
        embedMountedTextView()
    }

    func simulateTouchBeganForTesting(at localPoint: CGPoint) {
        (mountedTextView as? MarkdownSelectionTextView)?.simulateTouchBeganForTesting(localPoint)
    }

    func simulateTouchDownForTesting(character: Int) {
        (mountedTextView as? MarkdownSelectionTextView)?.simulateTouchDownForTesting(character: character)
    }

    /// The character drawn under `localPoint` in the mounted text view.
    func characterIndexForTesting(at localPoint: CGPoint) -> Int? {
        (mountedTextView as? MarkdownSelectionTextView)?.characterIndex(at: localPoint)
    }

    func coordinatedCopiedAttributedTextForTesting() -> NSAttributedString? {
        (mountedTextView as? MarkdownSelectionTextView)?.coordinatedCopiedAttributedText()
    }

    var selectionObserverForTesting: MarkdownSelectionObserverGestureRecognizer? {
        (mountedTextView as? MarkdownSelectionTextView)?.selectionObserverForTesting
    }

    private func embedMountedTextView() {
        guard let textView else { return }
        addSubview(textView)
        textView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: trailingAnchor),
            textView.topAnchor.constraint(equalTo: topAnchor),
            textView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
}

private struct SelectableTextDrawsUntilTouchedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// On in a chat, where text draws without a UITextView until something
    /// needs one (`SelectableTextView.drawsUntilTouched`).
    var selectableTextDrawsUntilTouched: Bool {
        get { self[SelectableTextDrawsUntilTouchedKey.self] }
        set { self[SelectableTextDrawsUntilTouchedKey.self] = newValue }
    }
}

private struct ChatQuoteSourceIDKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// A selectable passage can belong to a report without offering Pin.
    var chatQuoteSourceID: String? {
        get { self[ChatQuoteSourceIDKey.self] }
        set { self[ChatQuoteSourceIDKey.self] = newValue }
    }
}

private struct TextSelectionTintKey: EnvironmentKey {
    static let defaultValue: UIColor? = nil
}

extension EnvironmentValues {
    /// The selection tint for chat text drawn on a coloured surface (#697):
    /// a sent bubble is the accent, the colour selections take by default.
    var textSelectionTint: UIColor? {
        get { self[TextSelectionTintKey.self] }
        set { self[TextSelectionTintKey.self] = newValue }
    }
}

extension UIFont {
    /// Returns a font with the requested symbolic traits merged into the
    /// existing set, so chained calls (e.g. bold then italic) accumulate
    /// rather than replacing the entire trait collection.
    func withTraits(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        guard let descriptor = fontDescriptor.withSymbolicTraits(
            fontDescriptor.symbolicTraits.union(traits)
        ) else { return self }
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}
