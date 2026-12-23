//
//  ChatFreshnessLine.swift
//  Conduit
//
//  The end of the open chat's transcript says whether its rows are the
//  newest Hermes has, in a glyph rather than words:
//
//    checking       a dot breathing inside a still ring, in secondary grey
//                   (not the working blue: that colour means a bot is
//                   working, and nothing here is a bot)
//    confirmed      a green check that pops in, holds, and fades away
//    couldn't check a warning, the words and a Retry. A glyph can't say
//                   this, and it stays until a check succeeds
//
//  What to say comes from ChatFreshness (pure, tested). ChatFreshnessPacing
//  paces it once for both places it shows: a check that finishes at once
//  never shows, one that shows stays long enough to be seen, and a
//  confirmation leaves on its own.
//
//  It floats over the transcript's bottom edge, so it moves no row. With
//  the end of the transcript off screen, ChatJumpControls rings its
//  jump-to-latest button instead (ChatFreshnessRing): a turning arc while
//  checking, which closes into a green or red outline with the result.
//
//  Under Reduce Motion, in Low Power Mode and while the phone runs hot the
//  glyph holds still, as the orbs do (ConduitOrb.moves), and the checking
//  state gains a short caption: a frozen icon alone says nothing.
//

import SwiftUI

struct ChatFreshnessLine: View {
    /// The paced state (`ChatFreshnessPacing`).
    let shown: ChatFreshness
    var retry: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var devicePower = DevicePowerState.shared

    private var moves: Bool {
        !reduceMotion && ConduitOrb.moves(
            lowPowerMode: devicePower.isLowPowerModeEnabled,
            thermalState: devicePower.thermalState
        )
    }

    var body: some View {
        ZStack {
            switch shown {
            case .hidden:
                EmptyView()
            case .checking:
                checkingGlyph
                    .transition(.opacity)
            case .upToDate:
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.green)
                    .padding(6)
                    .background(.regularMaterial, in: Circle())
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.55).combined(with: .opacity))
                    // It only says so: a tap goes to the message under it.
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .accessibilityIdentifier("chat.freshness.confirmed")
            case .couldNotCheck:
                failurePill(AppLocalization.string("Couldn’t check for new messages", table: .chat), id: "chat.freshness.failed")
                    .transition(.opacity)
            case .couldNotRestore:
                failurePill(AppLocalization.string("Couldn’t restore this conversation", table: .chat), id: "chat.freshness.restoreFailed")
                    .transition(.opacity)
            }
        }
    }

    // MARK: - States

    private var checkingGlyph: some View {
        HStack(spacing: 6) {
            FreshnessBreathingDot(moves: moves)
            if !moves {
                Text(AppLocalization.string("Checking…"))
                    .scaledFont(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .accessibilityIdentifier("chat.freshness.checking")
    }

    private func failurePill(_ message: String, id: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .scaledFont(.caption.weight(.semibold))
                .foregroundStyle(Color.orange)
                .accessibilityHidden(true)
            Text(message)
                .scaledFont(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Button(action: retry) {
                Text(AppLocalization.string("Retry"))
                    .scaledFont(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.conduitAccent)
            .accessibilityIdentifier("chat.freshness.retry")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .background(.regularMaterial, in: Capsule())
        .dynamicTypeSize(...DynamicTypeSize.pinnedChromeCap)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }
}

/// Paces the chat's freshness for the glyph, the failure pill and the jump
/// button's ring alike, so scrolling between them restarts and announces
/// nothing.
struct ChatFreshnessPacing: ViewModifier {
    /// `ChatFreshness.resolve` over the chat on screen's facts.
    let freshness: ChatFreshness
    /// When the rows were last proved current: a confirmation shows only
    /// for what is left of its time.
    let confirmedAt: Date?
    let conversation: String
    @Binding var paced: ChatFreshnessShown
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var checkingShownAt: Date?

    /// A check shorter than this never shows: most opens settle inside it.
    static let checkingDelay: Duration = .milliseconds(600)
    /// Once shown, the check stays at least this long, so it reads as a
    /// check and not a flicker.
    static let checkingMinimum: TimeInterval = 0.4
    static let hideDelay: Duration = .milliseconds(250)
    /// How long the confirmation takes to fade away.
    static let fadeOut: TimeInterval = 0.6

    private struct Key: Hashable {
        let conversation: String
        let freshness: ChatFreshness
        /// A new proof while "up to date" is already resolved shows again.
        let proof: Date?
    }

    private var shown: ChatFreshness { paced.state(for: conversation) }

    func body(content: Content) -> some View {
        content
            .task(id: Key(
                conversation: conversation,
                freshness: freshness,
                proof: freshness == .upToDate ? confirmedAt : nil
            )) { await settle(to: freshness) }
            .onChange(of: shown) { _, now in announce(now) }
    }

    private func settle(to target: ChatFreshness) async {
        switch target {
        case .hidden:
            try? await Task.sleep(for: Self.hideDelay)
            guard !Task.isCancelled else { return }
            show(.hidden)
        case .checking:
            try? await Task.sleep(for: Self.checkingDelay)
            guard !Task.isCancelled else { return }
            show(.checking)
        case .upToDate:
            await holdCheckingBriefly()
            guard !Task.isCancelled else { return }
            // The state may have been resolved a while before this ran,
            // so the proof's age is read now.
            guard let remaining = ChatFreshness.confirmationRemaining(since: confirmedAt) else {
                show(.hidden)
                return
            }
            show(.upToDate)
            // Nothing re-resolves when the linger ends, so the fade is
            // this task's: it ends with the task if the state moves on.
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            show(.hidden, fadeDuration: Self.fadeOut)
        case .couldNotCheck, .couldNotRestore:
            await holdCheckingBriefly()
            guard !Task.isCancelled else { return }
            show(target)
        }
    }

    /// A check already showing stays its minimum, so a fast answer doesn't
    /// turn it into a flicker.
    private func holdCheckingBriefly() async {
        guard shown == .checking, let since = checkingShownAt else { return }
        let remaining = Self.checkingMinimum - Date().timeIntervalSince(since)
        if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
    }

    private func show(_ next: ChatFreshness, fadeDuration: TimeInterval? = nil) {
        let entry = ChatFreshnessShown(conversation: conversation, state: next)
        guard paced != entry else { return }
        let animation = fadeDuration.map { Animation.easeOut(duration: $0) }
            ?? ConduitMotion.ease(reduceMotion: reduceMotion)
        withAnimation(animation) { paced = entry }
        checkingShownAt = next == .checking ? Date() : nil
    }

    /// The glyph is for eyes; VoiceOver hears each change once, not a
    /// spinner.
    private func announce(_ now: ChatFreshness) {
        let text: String
        switch now {
        case .checking: text = AppLocalization.string("Checking for new messages…", table: .chat)
        case .upToDate: text = AppLocalization.string("Messages are up to date", table: .chat)
        case .couldNotCheck: text = AppLocalization.string("Couldn’t check for new messages", table: .chat)
        case .couldNotRestore: text = AppLocalization.string("Couldn’t restore this conversation", table: .chat)
        case .hidden: return
        }
        AccessibilityNotification.Announcement(text).post()
    }
}

/// A dot breathing inside a still ring. SwiftUI stops servicing the
/// TimelineView off screen, as for the orbs.
private struct FreshnessBreathingDot: View {
    let moves: Bool
    static let size: CGFloat = 14
    static let period: Double = 1.2

    var body: some View {
        TimelineView(.animation(paused: !moves)) { context in
            let phase = moves
                ? 0.5 + 0.5 * sin(2 * .pi * context.date.timeIntervalSinceReferenceDate / Self.period)
                : 1
            ZStack {
                Circle()
                    .strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1.5)
                Circle()
                    .fill(Color.secondary)
                    .padding(3.5)
                    .scaleEffect(0.55 + 0.45 * phase)
                    .opacity(0.45 + 0.55 * phase)
            }
            .frame(width: Self.size, height: Self.size)
        }
    }
}

/// The ring around the jump-to-latest button while the end of the transcript
/// is off screen: an arc turning while a check runs, which closes from where
/// it is into a full green or red outline with the result. Where motion
/// stops, the arc holds still and the outline is simply there, as it is for a
/// result whose arc this ring never drew.
struct ChatFreshnessRing: View {
    let outline: ChatFreshness.Outline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var devicePower = DevicePowerState.shared
    /// The arc is drawn and not yet closed, so a result grows from it.
    @State private var arcDrawn = false
    @State private var grewAt: Date?

    private var moves: Bool {
        !reduceMotion && ConduitOrb.moves(
            lowPowerMode: devicePower.isLowPowerModeEnabled,
            thermalState: devicePower.thermalState
        )
    }

    var body: some View {
        ZStack {
            if outline != .none {
                TimelineView(.animation(paused: !moves || (outline != .arc && grewAt == nil && !arcDrawn))) { context in
                    ring(at: context.date)
                }
                .transition(.opacity)
                .accessibilityIdentifier(identifier)
            }
        }
        .padding(-3)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { arcDrawn = outline == .arc }
        .onChange(of: outline) { _, now in
            switch now {
            case .arc:
                arcDrawn = true
                grewAt = nil
            case .success, .failure:
                if arcDrawn, moves { grewAt = Date() }
                arcDrawn = false
            case .none:
                arcDrawn = false
                grewAt = nil
            }
        }
        .task(id: grewAt) {
            guard grewAt != nil else { return }
            try? await Task.sleep(for: .seconds(ChatFreshness.outlineGrowth))
            guard !Task.isCancelled else { return }
            grewAt = nil
        }
    }

    private func ring(at date: Date) -> some View {
        let progress: Double = if outline == .arc {
            0
        } else if let grewAt {
            ChatFreshness.outlineProgress(elapsed: date.timeIntervalSince(grewAt))
        } else {
            // The frame between the result and its onChange is still the arc.
            arcDrawn && moves ? 0 : 1
        }
        let turn = moves
            ? date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4 * 360
            : 0
        let shape = Circle().trim(from: 0, to: ChatFreshness.outlineLength(progress: progress))
        let line = StrokeStyle(lineWidth: 1.8 + 0.7 * progress, lineCap: .round)
        return ZStack {
            shape.stroke(Color.secondary, style: line).opacity(1 - progress)
            // A layer each: one stroke changing colour animated a failure
            // through the green it held, unseen, while still an arc.
            shape.stroke(Color.green, style: line).opacity(outline.opacity(of: .success, progress: progress))
            shape.stroke(Color.red, style: line).opacity(outline.opacity(of: .failure, progress: progress))
        }
        .rotationEffect(.degrees(turn))
    }

    private var identifier: String {
        switch outline {
        case .none, .arc: "chat.freshness.ring"
        case .success: "chat.freshness.ring.success"
        case .failure: "chat.freshness.ring.failure"
        }
    }
}
