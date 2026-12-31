//
//  MinimisedLiveVoiceBar.swift
//  Conduit
//
//  A live call whose sheet was swiped away keeps running. This bar sits
//  above the composer while it does: tap it or swipe it up to bring the
//  sheet back, or mute or end the call from here. A reply being read aloud
//  shows its player here too (#759).
//

import SwiftUI

/// The call bar under a list column: the Chats list, a project's page,
/// Bots Home, Pulse and Artifacts. Split beside a chat or a room, that
/// conversation shows the bar by its composer, so the list leaves it to
/// it and the call shows once, not over both columns (issue 1534).
struct V2ListCallBar: View {
    @Environment(\.v2Shell) private var shell

    var body: some View {
        if !shell.hasChatBeside {
            MinimisedLiveVoiceBar()
        }
    }
}

struct MinimisedLiveVoiceBar: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        VStack(spacing: 0) {
            callBar
            ReadAloudPlayerBar(controller: appState.messageReadAloudController)
        }
    }

    @ViewBuilder
    private var callBar: some View {
        switch appState.minimisedLiveVoice {
        case .geminiLive?:
            GeminiLiveBarContent(controller: appState.geminiLiveController, jobs: appState.voiceBackgroundJobSupervisor, name: "Gemini Live")
        case .qwenLive?:
            GeminiLiveBarContent(controller: appState.qwenLiveController, jobs: appState.voiceBackgroundJobSupervisor, name: AppLocalization.string("Qwen Live"))
        case .grokLive?:
            GeminiLiveBarContent(controller: appState.grokLiveController, jobs: appState.voiceBackgroundJobSupervisor, name: "Grok Live")
        case .localLive?:
            GeminiLiveBarContent(
                controller: appState.localLiveController,
                jobs: appState.voiceBackgroundJobSupervisor,
                name: appState.localLiveVideoControllerCreated && appState.localLiveVideoController.isStreaming
                    ? "\(AppLocalization.string("Local Live")) · \(AppLocalization.string("Live video", table: .voice))"
                    : AppLocalization.string("Local Live")
            )
        case .gptLive?:
            GPTLiveBarContent(controller: appState.gptLiveController, jobs: appState.voiceBackgroundJobSupervisor)
        case nil:
            EmptyView()
        }
    }
}

private struct GeminiLiveBarContent: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var controller: GeminiLiveConversationController
    @ObservedObject var jobs: VoiceBackgroundJobSupervisor
    let name: String

    private var isFailed: Bool {
        if case .failed = controller.phase { return true }
        return false
    }

    var body: some View {
        LiveVoiceBarRow(
            name: name,
            status: status,
            symbol: symbol,
            thread: appState.liveCallBarSubject(thread: jobs.liveThread?.title),
            isFailed: isFailed,
            phase: callPhase,
            startedAt: jobs.liveCallStartedAt,
            isMuted: controller.isMicrophoneMuted,
            canMute: controller.isActive && !controller.isEnding,
            onRestore: appState.restoreMinimisedLiveVoice,
            onToggleMute: { controller.setMicrophoneMuted(!controller.isMicrophoneMuted) },
            onEnd: appState.endMinimisedLiveVoice
        )
    }

    private var status: String {
        switch controller.phase {
        case .idle: return AppLocalization.string("Not connected")
        case .connecting: return AppLocalization.string("Connecting…")
        case .reconnecting: return AppLocalization.string("Reconnecting…")
        case .listening: return controller.isMicrophoneMuted ? AppLocalization.string("Microphone muted", table: .voice) : AppLocalization.string("Listening")
        case .speaking: return AppLocalization.string("Speaking")
        case .paused: return AppLocalization.string("Paused")
        case .ending: return AppLocalization.string("Ending conversation…", table: .voice)
        case .failed: return AppLocalization.string("Call stopped. Tap to see why.", table: .voice)
        }
    }

    /// The phase V2's mini level bars draw.
    private var callPhase: LiveVoiceCallPhase {
        switch controller.phase {
        case .idle, .paused: return .idle
        case .connecting, .reconnecting: return .connecting
        case .listening: return controller.isMicrophoneMuted ? .muted : .listening
        case .speaking: return .speaking
        case .ending: return .ending
        case .failed: return .failed
        }
    }

    private var symbol: String {
        switch controller.phase {
        case .idle, .connecting, .reconnecting: return "antenna.radiowaves.left.and.right"
        case .listening: return controller.isMicrophoneMuted ? "mic.slash" : "waveform"
        case .speaking: return "speaker.wave.3.fill"
        case .paused: return "pause.circle"
        case .ending: return "hand.wave.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }
}

private struct GPTLiveBarContent: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var controller: GPTLiveConversationController
    @ObservedObject var jobs: VoiceBackgroundJobSupervisor

    private var isFailed: Bool {
        if case .failed = controller.phase { return true }
        return false
    }

    var body: some View {
        LiveVoiceBarRow(
            // The bar says what a metered call is billed to, like the call screen.
            name: name,
            status: status,
            symbol: symbol,
            thread: appState.liveCallBarSubject(thread: jobs.liveThread?.title),
            isFailed: isFailed,
            phase: callPhase,
            startedAt: jobs.liveCallStartedAt,
            isMuted: controller.isMicrophoneMuted,
            canMute: controller.isActive && !controller.isEnding,
            onRestore: appState.restoreMinimisedLiveVoice,
            onToggleMute: { controller.setMicrophoneMuted(!controller.isMicrophoneMuted) },
            onEnd: appState.endMinimisedLiveVoice
        )
    }

    private var name: String {
        switch controller.billing {
        case .api: return AppLocalization.string("GPT-Live · API key", table: .voice)
        case .nous: return AppLocalization.string("GPT-Live · Nous credits", table: .voice)
        case .subscription, nil: return "GPT-Live"
        }
    }

    private var status: String {
        switch controller.phase {
        case .idle: return AppLocalization.string("Not connected")
        case .connecting: return AppLocalization.string("Connecting…")
        case .reconnecting: return AppLocalization.string("Reconnecting…")
        case .listening: return controller.isMicrophoneMuted ? AppLocalization.string("Microphone muted", table: .voice) : AppLocalization.string("Listening")
        case .speaking: return AppLocalization.string("Speaking")
        case .paused: return AppLocalization.string("Paused")
        case .ending: return AppLocalization.string("Ending conversation…", table: .voice)
        case .failed: return AppLocalization.string("Call stopped. Tap to see why.", table: .voice)
        }
    }

    /// The phase V2's mini level bars draw.
    private var callPhase: LiveVoiceCallPhase {
        switch controller.phase {
        case .idle, .paused: return .idle
        case .connecting, .reconnecting: return .connecting
        case .listening: return controller.isMicrophoneMuted ? .muted : .listening
        case .speaking: return .speaking
        case .ending: return .ending
        case .failed: return .failed
        }
    }

    private var symbol: String {
        switch controller.phase {
        case .idle, .connecting, .reconnecting: return "antenna.radiowaves.left.and.right"
        case .listening: return controller.isMicrophoneMuted ? "mic.slash" : "waveform"
        case .speaking: return "speaker.wave.3.fill"
        case .paused: return "pause.circle"
        case .ending: return "hand.wave.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }
}

private struct LiveVoiceBarRow: View {
    let name: String
    let status: String
    let symbol: String
    /// The chat the call is attached to, if any.
    let thread: String?
    let isFailed: Bool
    let phase: LiveVoiceCallPhase
    /// When the call began, for V2's timer.
    let startedAt: Date?
    let isMuted: Bool
    let canMute: Bool
    let onRestore: () -> Void
    let onToggleMute: () -> Void
    let onEnd: () -> Void
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    @AppStorage(V2ShellPreference.key) private var usesV2 = V2ShellPreference.defaultValue
    /// How far the bar has risen under the finger; it springs back on release.
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.3, dampingFraction: 0.8)))
    private var lift: CGFloat = 0

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onRestore) {
                HStack(spacing: 10) {
                    if usesV2 {
                        V2CallLevelBars(phase: phase, barCount: 5, glows: false)
                            .frame(width: iconWidth * 1.3, height: iconWidth)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: symbol)
                            .scaledFont(.body.weight(.semibold))
                            .foregroundStyle(Color.conduitAura)
                            .frame(width: iconWidth)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: thread.map { "\(name) · \($0)" } ?? name)
                            .scaledFont(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if usesV2, let startedAt, !isFailed {
                            // The state and how long the call has run.
                            TimelineView(ConduitTickSchedule(interval: 1)) { context in
                                Text(verbatim: "\(status) · \(V2CallHeaderTitle.clock(max(0, context.date.timeIntervalSince(startedAt))))")
                                    .scaledFont(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    // VoiceOver reads the state without the
                                    // ticking time, so the label holds still.
                                    .accessibilityLabel(Text(verbatim: status))
                            }
                        } else {
                            Text(status)
                                .scaledFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Only the call's own area takes the drag: Mute and End keep a
            // press that drifts a little.
            .highPriorityGesture(restoreDrag)
            .accessibilityElement(children: .combine)
            .accessibilityHint(isFailed ? Text("Shows why the call stopped") : Text("Opens the call"))

            Button(action: onToggleMute) {
                Image(systemName: isMuted ? "mic.slash.fill" : "mic.fill")
                    .scaledFont(.body.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(!canMute)
            .accessibilityLabel(isMuted ? Text("Unmute microphone") : Text("Mute microphone"))

            Button(action: onEnd) {
                Image(systemName: "phone.down.fill")
                    .scaledFont(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(minWidth: 36, minHeight: 36)
                    .background(Circle().fill(Color.red))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("End call"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .conduitGlassControl(cornerRadius: 20, tint: .conduitAura.opacity(0.12))
        .offset(y: lift)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Swiping up brings the call back, the way swiping the sheet down put
    /// it away. It outranks the restore button's tap once the finger moves;
    /// a tap still opens the call. The whole bar rises with it.
    private var restoreDrag: some Gesture {
        DragGesture(minimumDistance: MinimisedLiveVoiceBarDrag.minimumDistance, coordinateSpace: .global)
            .updating($lift) { value, state, _ in
                state = MinimisedLiveVoiceBarDrag.lift(for: value.translation)
            }
            .onEnded { value in
                if MinimisedLiveVoiceBarDrag.restoresCall(
                    translation: value.translation,
                    predictedEndTranslation: value.predictedEndTranslation
                ) {
                    onRestore()
                }
            }
    }
}

/// How the minimised call's bar answers a drag.
enum MinimisedLiveVoiceBarDrag {
    /// Movement below this is still a tap that opens the call.
    static let minimumDistance: CGFloat = 12
    /// The furthest the bar rises under the finger.
    static let maxLift: CGFloat = 56
    /// Letting go after rising this far restores the call.
    static let restoreDistance: CGFloat = 32
    /// A quick flick restores it sooner, when it would carry this far.
    static let flickDistance: CGFloat = 96

    /// The bar's offset during a drag: upward only, following the finger
    /// at first and slowing as it nears `maxLift`, so it never leaves the
    /// composer far behind. Sideways movement takes away from the rise, so
    /// a drag that won't restore barely moves the bar.
    static func lift(for translation: CGSize) -> CGFloat {
        let rise = max(0, -translation.height - abs(translation.width))
        guard rise > 0 else { return 0 }
        return -maxLift * rise / (rise + maxLift)
    }

    /// Whether letting go restores the call: a mostly upward drag past
    /// `restoreDistance`, or a flick heading mostly up that would carry
    /// past `flickDistance`. A sideways or downward drag leaves the bar
    /// where it is.
    static func restoresCall(translation: CGSize, predictedEndTranslation: CGSize) -> Bool {
        let rise = -translation.height
        guard rise > 0 else { return false }
        if rise >= restoreDistance, rise > abs(translation.width) { return true }
        let predictedRise = -predictedEndTranslation.height
        return predictedRise >= flickDistance && predictedRise > abs(predictedEndTranslation.width)
    }
}
