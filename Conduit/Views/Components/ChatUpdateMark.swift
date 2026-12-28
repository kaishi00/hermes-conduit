import SwiftUI

/// The open chat is being read and it's taking a while: a breathing dot over
/// the composer or, scrolled up, an arc round the jump-to-latest button. It
/// takes no room in the chat and no touches.
struct ChatUpdateMark: View {
    static var spoken: String { AppLocalization.string("Checking for new messages…", table: .chat) }

    var isRing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var dotSize: CGFloat = 13
    @ObservedObject private var devicePower = DevicePowerState.shared

    private var moves: Bool {
        !reduceMotion && ConduitOrb.moves(
            lowPowerMode: devicePower.isLowPowerModeEnabled,
            thermalState: devicePower.thermalState
        )
    }

    var body: some View {
        if isRing {
            mark
                .padding(-3)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        } else {
            mark
                .frame(width: dotSize, height: dotSize)
                .padding(6)
                .background(.regularMaterial, in: Circle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: Self.spoken))
                .accessibilityIdentifier("chat.checking")
                .allowsHitTesting(false)
        }
    }

    private var mark: some View {
        TimelineView(.animation(paused: !moves)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            if isRing {
                Circle().trim(from: 0, to: 0.28)
                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(moves ? time.truncatingRemainder(dividingBy: 1.4) / 1.4 * 360 : 0))
            } else {
                let breath = moves ? 0.5 + 0.5 * sin(time * (2 * .pi / 1.2)) : 1
                Circle().fill(Color.secondary)
                    .padding(2)
                    .scaleEffect(0.6 + 0.4 * breath)
                    .opacity(0.45 + 0.55 * breath)
            }
        }
    }
}

/// The open chat couldn't be read: over the composer until a read works.
struct ChatUpdateFailure: View {
    let display: ChatUpdateDisplay
    /// Read here, so what it looks at doesn't redraw the transcript.
    let facts: @MainActor () -> ChatUpdateFacts
    let retry: @MainActor () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let facts = facts()
        let shows = display.status(for: facts) == .failed
        ZStack {
            if shows {
                ChatRestorePill(
                    message: AppLocalization.string("Couldn’t check for new messages", table: .chat),
                    isRetrying: facts.checking,
                    identifier: "chat.checkFailed",
                    retry: retry
                )
                .padding(.horizontal, 18)
                .padding(.bottom, 4)
                .transition(.opacity)
            }
        }
        .animation(ConduitMotion.makeRoom(reduceMotion: reduceMotion), value: shows)
    }
}
