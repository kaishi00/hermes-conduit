import SwiftUI

/// Beside a running step's words: "· 40%" by its own word, else "· up to
/// 1m 30s", the longest it can last.
struct ToolStepBarText: View {
    @ObservedObject private var appLanguage = AppLanguageStore.shared
    let bar: ToolStepBar

    var body: some View {
        if bar.fraction != nil, let words = bar.words() {
            label(words)
        } else if let startedAt = bar.startedAt, let words = bar.words() {
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                // Its room is kept from the start, so a command's row doesn't
                // change its size in the middle of a chat.
                let shows = bar.share(at: context.date) != nil
                label(words)
                    .accessibilityLabel(bar.words(spoken: true) ?? words)
                    .opacity(shows ? 1 : 0)
                    .accessibilityHidden(!shows)
            }
        }
    }

    private func label(_ words: String) -> some View {
        Text(verbatim: "· \(words)")
            .scaledFont(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
    }
}

/// How far a running step is. Drawn only: the words beside the step say the
/// same. Laid over its row, so it takes no room of its own.
struct ToolStepBarTrack: View {
    let bar: ToolStepBar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A command's limit is only the most it may take: quieter than a wait's.
    private var isQuiet: Bool { bar.fraction == nil && bar.limit?.isWait != true }

    var body: some View {
        Group {
            if let fraction = bar.fraction {
                track(fraction)
            } else if let startedAt = bar.startedAt {
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    if let share = bar.share(at: context.date) { track(share) }
                }
            }
        }
        .frame(maxWidth: 240)
        .frame(height: isQuiet ? 2 : 3)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func track(_ share: Double) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule()
                    .fill(isQuiet ? Color.secondary : Color.conduitAccent)
                    .frame(width: proxy.size.width * share)
                    .animation(reduceMotion ? nil : .linear(duration: 1), value: share)
            }
        }
    }
}
