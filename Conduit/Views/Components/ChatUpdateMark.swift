import SwiftUI

extension ChatUpdateStatus {
    var spoken: String {
        switch self {
        case .hidden: ""
        case .checking: AppLocalization.string("Checking for new messages…", table: .chat)
        case .confirmed: AppLocalization.string("Messages are up to date", table: .chat)
        case .failed: AppLocalization.string("Couldn’t check for new messages", table: .chat)
        case .restoreFailed: AppLocalization.string("Couldn’t restore this conversation", table: .chat)
        case .offline: AppLocalization.string("Can't reach Hermes")
        }
    }
}

/// Either the glyph at the latest message or the outline of the jump button.
/// This view neither reserves transcript space nor changes the button's hit area.
struct ChatUpdateMark: View {
    let status: ChatUpdateStatus
    var isRing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @ScaledMetric(relativeTo: .caption) private var glyphSize: CGFloat = 15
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
                .frame(width: glyphSize, height: glyphSize)
                .padding(6)
                .background(.regularMaterial, in: Circle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: status.spoken))
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var mark: some View {
        if status == .checking {
            TimelineView(.animation(paused: !moves)) { context in
                let time = context.date.timeIntervalSinceReferenceDate
                if isRing {
                    Circle().trim(from: 0, to: 0.28)
                        .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(moves ? time.truncatingRemainder(dividingBy: 1.4) / 1.4 * 360 : 0))
                } else {
                    let breath = moves ? 0.5 + 0.5 * sin(time * (2 * .pi / 1.2)) : 1
                    ZStack {
                        Circle().strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1.5)
                        Circle().fill(Color.secondary)
                            .padding(3.5)
                            .scaleEffect(0.55 + 0.45 * breath)
                            .opacity(0.45 + 0.55 * breath)
                    }
                }
            }
        } else if isRing {
            Circle().stroke(
                status == .confirmed ? Color.green : Color.red,
                style: StrokeStyle(lineWidth: 2.5, dash: differentiateWithoutColor && status != .confirmed ? [3, 3] : [])
            )
        } else {
            Image(systemName: status == .confirmed ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.system(size: glyphSize, weight: .semibold))
                .foregroundStyle(status == .confirmed ? Color.green : Color.red)
        }
    }
}
