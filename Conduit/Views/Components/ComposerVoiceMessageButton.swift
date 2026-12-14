//
//  ComposerVoiceMessageButton.swift
//  Conduit
//
//  The composer's mic when Chat voice button is Voice message (issue
//  4082): the same button with the keyboard up or down. A tap records a
//  voice message to listen back before Send; a press held past a moment
//  records until let go and sends, unless the finger slid away; slid up,
//  it locks, the recording goes on once the finger lifts, and the button
//  is its Send, with Pause/Resume above it. Until issue 4082 the round
//  button beside the composer did this, and the composer's own mic only
//  dictated.
//

import SwiftUI

struct ComposerVoiceMessageButton: View {
    @ObservedObject var recorder: VoiceMessageRecorder
    /// The chat takes a voice message now (`ComposerBar`'s dictation rule:
    /// the composer is enabled and no voice conversation has the mic).
    let canRecord: Bool
    /// Looks ready through a short resync, as the dictate button does.
    let looksAvailable: Bool
    /// The chat on screen when this was drawn.
    let sessionID: String?
    /// Starts a recording for the chat on screen, if it is still the chat
    /// named (the one the press began in); false when it isn't.
    let start: (String?) async -> Bool
    /// Stops this take and sends it once.
    let sendWhenStopped: (UInt64) async -> Void
    /// A press began (true) or ended (false), so the composer holds its
    /// layout under the finger meanwhile.
    var pressChanged: (Bool) -> Void = { _ in }

    /// How long a press lasts before it records while held.
    static let holdToRecordDelay: TimeInterval = 0.3
    /// How far the finger slides away before letting go cancels.
    static let slideToCancelDistance: CGFloat = 80
    /// How far up the finger slides to lock a held recording: short of the
    /// cancel distance, so sliding straight up locks before it cancels.
    static let slideToLockDistance: CGFloat = 60

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.voiceMessageLockDrawnByHost) private var lockDrawnByHost
    /// When the press that may become a held recording began.
    @State private var pressBegan: Date?
    /// The finger slid far enough away that letting go throws the held
    /// recording away.
    @State private var releaseCancels = false
    /// This press became a held recording (whether or not it started).
    @State private var holdStarted = false
    /// How far toward the lock the finger has slid, 0...1, for the lock's
    /// pill above the button.
    @State private var lockProgress: CGFloat = 0
    /// Down on the button; resets on release and on a cancelled press.
    @GestureState private var isPressing = false

    /// The recorder's take is this chat's. Another chat's recording (one
    /// still sending after a switch) leaves this mic dimmed as Record,
    /// never showing that chat's Send.
    private var ownsRecording: Bool {
        Self.ownsRecording(recorderSession: recorder.sessionID, isActive: recorder.isActive, sessionID: sessionID)
    }

    static func ownsRecording(recorderSession: String?, isActive: Bool, sessionID: String?) -> Bool {
        !isActive || recorderSession == sessionID
    }

    private var isHeld: Bool { recorder.isHeld && ownsRecording }
    private var isLocked: Bool { recorder.isLocked && ownsRecording }

    /// Held, it takes the release; locked, it is the message's Send.
    private var canAct: Bool {
        Self.canAct(canRecord: canRecord, isActive: recorder.isActive, isHeld: isHeld, isLocked: isLocked)
    }

    /// A held press's delayed start records only if the chat it began in
    /// is still the one open.
    static func pressStarts(pressedIn: String?, open: String?) -> Bool {
        pressedIn == open
    }

    static func canAct(canRecord: Bool, isActive: Bool, isHeld: Bool, isLocked: Bool) -> Bool {
        canRecord && (!isActive || isHeld || isLocked)
    }

    private var isRecordingHeld: Bool {
        isHeld && (recorder.phase == .starting || recorder.phase == .recording)
    }

    private var label: String {
        isLocked
            ? AppLocalization.string("Send voice message", table: .voice)
            : AppLocalization.string("Record voice message", table: .voice)
    }

    var body: some View {
        face
            .gesture(holdToRecord)
            // A press the system took away never reaches onEnded. A turn
            // later, so a normal release's onEnded goes first.
            .onChange(of: isPressing) { _, pressing in
                guard !pressing else { return }
                Task { @MainActor in finishPress(cancelled: true) }
            }
            .opacity((ownsRecording && looksAvailable) || canAct ? 1 : 0.55)
            .allowsHitTesting((ownsRecording && looksAvailable) || canAct)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(label)
            .accessibilityHint(isLocked || !canAct
                ? ""
                : AppLocalization.string("Records a voice message. Or touch and hold to record, and let go to send.", table: .voice))
            .accessibilityAction { tap() }
            .accessibilityIdentifier("composer.voiceMessage")
            .accessibilityShowsLargeContentViewer {
                Label(label, systemImage: isLocked ? "arrow.up" : ChatVoiceButtonAction.voiceMessage.symbol)
            }
            .macTooltip(label)
            // Above the button, outside its press: the lock to slide to
            // while held, then a locked recording's Pause/Resume, which
            // works even while its Send waits for the chat. The chat's
            // screen draws them itself, outside its edge bar, which takes
            // no touch above the composer; elsewhere (a chat beside) the
            // button does.
            .overlay(alignment: .top) {
                if !lockDrawnByHost {
                    V2VoiceMessageLockAccessory(recorder: recorder, lockProgress: lockProgress)
                }
            }
            .anchorPreference(key: VoiceMessageLockPlacementKey.self, value: .bounds) { bounds in
                lockDrawnByHost ? VoiceMessageLockPlacement(micBounds: bounds, lockProgress: lockProgress) : nil
            }
    }

    private var face: some View {
        Group {
            if isLocked {
                if recorder.isSendRequested || recorder.isSending {
                    ProgressView().tint(Color.black.opacity(0.82))
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.82))
                }
            } else {
                Image(systemName: ChatVoiceButtonAction.voiceMessage.symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isRecordingHeld ? Color.red : (looksAvailable ? Color.primary : Color.secondary))
                    .symbolEffect(.pulse, isActive: isRecordingHeld && !reduceMotion)
            }
        }
        .contentTransition(.symbolEffect(.replace))
        .frame(width: ComposerBar.controlSize, height: ComposerBar.controlSize)
        .conduitGlassControl(
            cornerRadius: ComposerBar.controlSize / 2,
            tint: isLocked
                ? Color.conduitAccent
                : (isRecordingHeld ? .red.opacity(0.16) : .primary.opacity(0.025)),
            interactive: false
        )
        .padding(ComposerBar.controlHitPadding)
        .contentShape(Rectangle())
    }

    private func tap() {
        guard canAct else { return }
        if isLocked {
            // Recording or paused: stops, and goes once. A second tap
            // while it's on its way does nothing, so it doesn't buzz.
            guard !recorder.isSendRequested else { return }
            Haptics.medium()
            let take = recorder.take
            Task { await sendWhenStopped(take) }
            return
        }
        Haptics.medium()
        let session = sessionID
        Task { _ = await start(session) }
    }

    /// Measured on the screen, not on the button: the composer can move
    /// under a held finger (the keyboard going as the field gives way to
    /// the recording), and that must not read as a slide.
    private var holdToRecord: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                guard canAct else { return }
                if pressBegan == nil {
                    let began = Date()
                    // A chat opened during the delay never gets this
                    // press's recording.
                    let session = sessionID
                    pressBegan = began
                    releaseCancels = false
                    pressChanged(true)
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(Self.holdToRecordDelay))
                        // Still the same press, and still down.
                        guard pressBegan == began, !recorder.isActive else { return }
                        Haptics.medium()
                        holdStarted = true
                        recorder.isHeld = true
                        if !(await start(session)) { recorder.isHeld = false }
                    }
                }
                guard recorder.isHeld else { return }
                let up = -value.translation.height
                lockProgress = min(1, max(0, up / Self.slideToLockDistance))
                // Mostly up, far enough: locked, and the rest of this press
                // (its release included) does nothing.
                if up >= Self.slideToLockDistance, abs(value.translation.width) < up {
                    if recorder.lock() {
                        Haptics.medium()
                        releaseCancels = false
                        lockProgress = 0
                        return
                    }
                }
                let distance = hypot(value.translation.width, value.translation.height)
                let cancels = distance > Self.slideToCancelDistance
                if cancels != releaseCancels {
                    releaseCancels = cancels
                    Haptics.selection()
                }
            }
            .updating($isPressing) { _, pressing, _ in pressing = true }
            .onEnded { _ in finishPress(cancelled: false) }
    }

    /// The press ended: let go, or taken away by the system (an alert such
    /// as the first microphone permission, a call, Control Center).
    private func finishPress(cancelled: Bool) {
        guard pressBegan != nil else { return }
        let held = holdStarted
        let cancels = releaseCancels
        pressBegan = nil
        releaseCancels = false
        holdStarted = false
        lockProgress = 0
        defer { pressChanged(false) }
        guard held else {
            // A tap, not a hold.
            if !cancelled, canAct { tap() }
            return
        }
        // The recording couldn't start (its reason is showing), or it was
        // locked: letting go leaves it running, with its controls.
        guard recorder.isHeld else { return }
        recorder.isHeld = false
        // Nobody let go: the recording carries on with its Stop button,
        // to preview before sending.
        guard !cancelled else { return }
        if cancels {
            Haptics.light()
            recorder.cancel()
            return
        }
        // This recording only: one cancelled or replaced meanwhile (a tap
        // starting another) is never stopped or sent by this release. A
        // start still coming up is waited on briefly; one that waits on
        // longer is left to its Stop button rather than sent much later.
        let take = recorder.take
        Task { await sendWhenStopped(take) }
    }
}
