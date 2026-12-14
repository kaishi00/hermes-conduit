//
//  VoiceMessageBar.swift
//  Conduit
//
//  The composer while a voice message is recorded, then previewed: throw
//  it away, stop, listen back and send. Shown in place of the message
//  field; the typed draft waits underneath. A recording locked from the
//  composer's mic (slide up while held) shows a lock and Cancel here,
//  with Pause/Resume above the mic, which becomes its Send.
//

import SwiftUI

struct VoiceMessageBar: View {
    @ObservedObject var recorder: VoiceMessageRecorder
    /// Sends the recorded message. A closure rather than AppState, so the
    /// bar doesn't redraw with every AppState change.
    let send: () -> Void

    private static let controlSize: CGFloat = 36

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                switch recorder.phase {
                case .recorded:
                    discardButton
                    if let recording = recorder.recording {
                        preview(recording)
                        sendButton
                    }
                default:
                    if recorder.isLocked {
                        lockGlyph
                        VoiceMessageRecordingRow(meter: recorder.meter, phase: recorder.phase, isHeld: false, showsLevels: false)
                        lockedCancelButton
                    } else {
                        discardButton
                        VoiceMessageRecordingRow(meter: recorder.meter, phase: recorder.phase, isHeld: recorder.isHeld)
                        if !recorder.isHeld {
                            stopButton
                        }
                    }
                }
            }
            if recorder.phase == .recorded, let words = recorder.recording?.transcript, !words.isEmpty {
                Text(verbatim: words)
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .padding(.horizontal, 6)
                    .accessibilityLabel(AppLocalization.string("Transcript: \(words)"))
            }
            if let message = recorder.errorMessage {
                Text(verbatim: message)
                    .scaledFont(.footnote)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    private var discardButton: some View {
        Button {
            Haptics.light()
            recorder.cancel()
        } label: {
            Image(systemName: "trash")
                .scaledFont(.body.weight(.semibold))
                .conduitFixedGlyph()
                .foregroundStyle(.secondary)
                .frame(width: Self.controlSize, height: Self.controlSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(recorder.isSending)
        .accessibilityLabel(AppLocalization.string("Delete voice message", table: .voice))
    }

    /// Where the trash sits: the recording is locked, hands-free.
    private var lockGlyph: some View {
        Image(systemName: "lock")
            .scaledFont(.body.weight(.semibold))
            .conduitFixedGlyph()
            .foregroundStyle(.secondary)
            .frame(width: Self.controlSize, height: Self.controlSize)
            .accessibilityHidden(true)
    }

    /// A locked recording's Cancel: thrown away, nothing sent.
    private var lockedCancelButton: some View {
        Button {
            Haptics.light()
            recorder.cancel()
        } label: {
            Text(AppLocalization.string("Cancel"))
                .scaledFont(.subheadline.weight(.semibold))
                .foregroundStyle(Color.conduitAccent)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minHeight: Self.controlSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(recorder.isSending)
        .accessibilityIdentifier("voiceMessage.cancel")
    }

    private var stopButton: some View {
        Button {
            Haptics.light()
            Task { await recorder.stop() }
        } label: {
            Group {
                if recorder.phase == .recording {
                    Image(systemName: "stop.fill")
                        .scaledFont(.body.weight(.semibold))
                        .conduitFixedGlyph()
                        .foregroundStyle(.white)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: Self.controlSize, height: Self.controlSize)
            .background(Color.red, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(recorder.phase != .recording)
        .accessibilityLabel(AppLocalization.string("Stop recording", table: .voice))
    }

    private func preview(_ recording: VoiceMessageRecorder.Recording) -> some View {
        InlineAudioClipView(
            id: "voice-message-preview:\(recording.url.lastPathComponent)",
            name: AppLocalization.string("Voice message, \(VoiceMessage.durationLabel(recording.duration))", table: .voice),
            filename: recording.url.lastPathComponent,
            style: .card,
            opening: false,
            load: {
                let url = recording.url
                return await Task.detached { try? Data(contentsOf: url) }.value
            },
            openFull: {},
            showsOpenButton: false
        )
    }

    private var sendButton: some View {
        Button {
            send()
        } label: {
            Group {
                if recorder.isSending {
                    ProgressView().tint(Color.black.opacity(0.82))
                } else {
                    Image(systemName: "arrow.up")
                        .scaledFont(.body.weight(.bold))
                        .conduitFixedGlyph()
                        .foregroundStyle(Color.black.opacity(0.82))
                }
            }
            .frame(width: Self.controlSize, height: Self.controlSize)
            .background(Color.conduitAccent, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(recorder.isSending)
        .accessibilityLabel(AppLocalization.string("Send voice message", table: .voice))
    }
}

/// The recording's red dot, time and moving level bars. Observes only the
/// meter, so its many updates redraw this row and nothing else.
private struct VoiceMessageRecordingRow: View {
    @ObservedObject var meter: VoiceMessageRecorder.Meter
    let phase: VoiceMessageRecorder.Phase
    let isHeld: Bool
    /// The moving bars; a locked recording's row leaves them out for its
    /// Cancel, as the issue's mock draws it.
    var showsLevels = true

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
                .opacity(phase == .recording ? 1 : 0.4)
            Text(verbatim: VoiceMessage.durationLabel(meter.elapsed))
                .scaledFont(.subheadline.monospacedDigit().weight(.semibold))
                // The time never gives way to what's beside it.
                .fixedSize()
            if phase == .paused {
                Text(AppLocalization.string("Paused"))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            } else if isHeld {
                Text(AppLocalization.string("Release to send, slide away to cancel", table: .voice))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            } else if phase == .starting {
                Text(AppLocalization.string("Starting…"))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
            } else if showsLevels {
                levelBars
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 36)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(phase == .paused
            ? AppLocalization.string("Voice message paused, \(VoiceMessage.durationLabel(meter.elapsed))", table: .voice)
            : AppLocalization.string("Recording voice message, \(VoiceMessage.durationLabel(meter.elapsed))", table: .voice))
    }

    private var levelBars: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(paddedLevels.enumerated()), id: \.offset) { _, level in
                Capsule()
                    .fill(Color.primary.opacity(0.55))
                    .frame(width: 3, height: 4 + 18 * CGFloat(level))
            }
        }
        .frame(height: 22)
        .accessibilityHidden(true)
    }

    /// Always the full row of bars, quiet ones first until it fills.
    private var paddedLevels: [Float] {
        let missing = VoiceMessageRecorder.levelCount - meter.levels.count
        return Array(repeating: 0, count: max(0, missing)) + meter.levels
    }
}

/// Above the composer's mic while it records a voice message: the lock to
/// slide up to while it's held (filling as the finger nears it), then,
/// once locked, Pause or Resume. The mic itself is the locked recording's
/// Send.
struct V2VoiceMessageLockAccessory: View {
    @ObservedObject var recorder: VoiceMessageRecorder
    /// How far toward the lock the held finger has slid, 0...1.
    let lockProgress: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let width: CGFloat = 44
    private static let pillHeight: CGFloat = 76
    /// The gap between the accessory and the top of the button.
    private static let gap: CGFloat = 14

    private var showsLock: Bool {
        recorder.isHeld && (recorder.phase == .starting || recorder.phase == .recording)
    }

    private var showsPause: Bool {
        recorder.isLocked && !recorder.isSendRequested
            && (recorder.phase == .recording || recorder.phase == .paused)
    }

    var body: some View {
        Group {
            if showsLock {
                lockPill
            } else if showsPause {
                pauseButton
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsLock)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsPause)
    }

    private var lockPill: some View {
        VStack(spacing: 10) {
            Image(systemName: lockProgress >= 1 ? "lock.fill" : "lock")
                .scaledFont(.body.weight(.semibold))
                .conduitFixedGlyph()
            Image(systemName: "chevron.up")
                .scaledFont(.footnote.weight(.bold))
                .conduitFixedGlyph()
                .opacity(1 - Double(lockProgress) * 0.6)
        }
        .foregroundStyle(Color.conduitAccent)
        .frame(width: Self.width, height: Self.pillHeight)
        .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
        // Above the button, rising a little toward the finger as it slides.
        .offset(y: -(Self.pillHeight + Self.gap) - (reduceMotion ? 0 : 10 * lockProgress))
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppLocalization.string("Slide up to lock", table: .voice))
        .accessibilityIdentifier("voiceMessage.lock")
    }

    private var pauseButton: some View {
        let paused = recorder.phase == .paused
        return Button {
            Haptics.light()
            if paused { recorder.resume() } else { recorder.pause() }
        } label: {
            Image(systemName: paused ? "mic.fill" : "pause.fill")
                .scaledFont(.body.weight(.bold))
                .conduitFixedGlyph()
                .foregroundStyle(Color.black.opacity(0.82))
                .frame(width: Self.width, height: Self.width)
                .background(Color.conduitAccent, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(recorder.isSending)
        .offset(y: -(Self.width + Self.gap))
        .transition(.opacity.combined(with: .scale(scale: 0.6)))
        .accessibilityLabel(paused
            ? AppLocalization.string("Resume recording", table: .voice)
            : AppLocalization.string("Pause recording", table: .voice))
        .accessibilityIdentifier("voiceMessage.pause")
    }
}

/// Where the composer's voice message mic is, and how far its held finger
/// has slid toward the lock, for a host that draws the lock and Pause above
/// the mic itself (`voiceMessageLockAccessoryHost`).
struct VoiceMessageLockPlacement {
    let micBounds: Anchor<CGRect>
    let lockProgress: CGFloat
}

struct VoiceMessageLockPlacementKey: PreferenceKey {
    static let defaultValue: VoiceMessageLockPlacement? = nil
    static func reduce(value: inout VoiceMessageLockPlacement?, nextValue: () -> VoiceMessageLockPlacement?) {
        value = nextValue() ?? value
    }
}

private struct VoiceMessageLockDrawnByHostKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The chat's screen draws the mic's lock and Pause above it, outside
    /// the composer's bar: the mic only says where it is.
    var voiceMessageLockDrawnByHost: Bool {
        get { self[VoiceMessageLockDrawnByHostKey.self] }
        set { self[VoiceMessageLockDrawnByHostKey.self] = newValue }
    }
}

extension View {
    /// Draws the composer mic's lock and Pause/Resume above it from here,
    /// over the whole chat, rather than from the mic. A bar at the screen's
    /// edge (iOS 26's `safeAreaBar`) takes no touch outside its own
    /// bounds, so a Pause drawn from the mic, above the composer, couldn't
    /// be tapped there.
    func voiceMessageLockAccessoryHost(recorder: VoiceMessageRecorder) -> some View {
        environment(\.voiceMessageLockDrawnByHost, true)
            .overlayPreferenceValue(VoiceMessageLockPlacementKey.self) { placement in
                GeometryReader { proxy in
                    if let placement {
                        let mic = proxy[placement.micBounds]
                        // As from the mic: its top, the accessory offsetting itself up.
                        Color.clear
                            .frame(width: mic.width, height: mic.height)
                            .allowsHitTesting(false)
                            .overlay(alignment: .top) {
                                V2VoiceMessageLockAccessory(recorder: recorder, lockProgress: placement.lockProgress)
                            }
                            .position(x: mic.midX, y: mic.midY)
                    }
                }
            }
    }
}
