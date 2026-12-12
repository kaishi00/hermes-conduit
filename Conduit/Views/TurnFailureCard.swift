import SwiftUI

/// A turn that ended on an error, drawn as the big assistants draw one
/// (Claude, ChatGPT, Gemini, Hermes Desktop's error card): what failed in a
/// line, what to do next, when a limit lifts in this device's own time,
/// Retry and Switch model where they help, and the raw error folded under
/// Details with Copy (Turn errors in docs/FEATURE_MAP.md).
///
/// Hermes' words are shown when it wrote them for a person (it sent a
/// `notice`); otherwise its text may be the raw provider error, so the card
/// says it in its own words and keeps that text under Details.
struct TurnFailureCard: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let message: ChatMessage
    let failure: TurnFailure
    @Environment(\.chatRowState) private var rowState
    @Environment(\.chatRowActions) private var rowActions
    @Environment(\.chatRowDisclosure) private var disclosure
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Acted on, not observed: what a row shows comes from `rowState`.
    private var appState: AppState { rowActions.required }
    @State private var showsDetails = false
    @State private var confirmsRetry = false
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol)
                    .scaledFont(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(title)
                    .scaledFont(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            Text(shownText)
                .scaledFont(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            let now = Date()
            if let resetAt = failure.resetAt, resetAt > now {
                // Include `now` so the initial render sees the current time,
                // then fire once at `resetAt` so the line disappears on time
                // without ticking forever; `.relative` updates itself meanwhile.
                TimelineView(.explicit([now, resetAt])) { context in
                    if resetAt > context.date {
                        Label {
                            Text(AppLocalization.string("Resets at \(Self.formattedResetTime(resetAt, now: context.date))", table: .chat))
                            + Text(verbatim: " · ")
                            + Text(resetAt, style: .relative)
                        } icon: {
                            Image(systemName: "clock")
                        }
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            actions

            if showsDetails {
                details
                    .transition(.opacity)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(tint.opacity(0.25), lineWidth: 1)
        )
        .accessibilityIdentifier("chat.turnFailureCard")
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            copied = false
        }
        .confirmationDialog(
            AppLocalization.string("Retry this reply?", table: .chat),
            isPresented: $confirmsRetry,
            titleVisibility: .visible
        ) {
            Button(AppLocalization.string("Retry")) { retry() }
        } message: {
            Text(AppLocalization.string("Steps ran for this reply, and retrying runs them again.", table: .chat))
        }
    }

    /// Retry, Switch model and Details on one line when they fit; a longer
    /// language or a larger text size puts Details, then each button, on a
    /// line of its own. The vertical fallback lets long labels wrap cleanly.
    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                retryButton(singleLine: true)
                switchModelButton(singleLine: true)
                Spacer(minLength: 0)
                detailsButton(singleLine: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    retryButton(singleLine: true)
                    switchModelButton(singleLine: true)
                }
                detailsButton(singleLine: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                retryButton(singleLine: false)
                switchModelButton(singleLine: false)
                detailsButton(singleLine: false)
            }
        }
        .scaledFont(.footnote.weight(.medium))
        .controlSize(.small)
        .tint(tint)
    }

    /// Only the newest reply, while it answers the last message sent:
    /// /retry sends that message again, as the reply's ⋯ does.
    @ViewBuilder
    private func retryButton(singleLine: Bool) -> some View {
        if failure.offersRetry, message.id == rowState.retryableReplyID {
            Button {
                if AppState.latestTurnRanTools(in: appState.messages) {
                    confirmsRetry = true
                } else {
                    retry()
                }
            } label: {
                Label(AppLocalization.string("Retry"), systemImage: "arrow.clockwise")
                    .lineLimit(singleLine ? 1 : nil)
                    .fixedSize(horizontal: false, vertical: !singleLine)
            }
            .buttonStyle(.bordered)
            .disabled(rowState.isBusy || rowState.isOffline || !rowState.canQuoteIntoComposer)
        }
    }

    @ViewBuilder
    private func switchModelButton(singleLine: Bool) -> some View {
        if failure.offersSwitchModel {
            Button {
                Haptics.selection()
                appState.showModelPicker = true
            } label: {
                Label(AppLocalization.string("Switch model", table: .chat), systemImage: "cpu")
                    .lineLimit(singleLine ? 1 : nil)
                    .fixedSize(horizontal: false, vertical: !singleLine)
            }
            .buttonStyle(.bordered)
            .disabled(rowState.isOffline)
        }
    }

    private func detailsButton(singleLine: Bool) -> some View {
        Button {
            Haptics.selection()
            let opens = !showsDetails
            // Anchor this row in the transcript before resizing, as other
            // expandable transcript rows do.
            disclosure?.willToggle(message.id, to: opens)
            withAnimation(ConduitMotion.ease(reduceMotion: reduceMotion)) { showsDetails = opens }
        } label: {
            Label(
                AppLocalization.string("Details"),
                systemImage: showsDetails ? "chevron.up" : "chevron.down"
            )
            .labelStyle(.titleAndIcon)
            .lineLimit(singleLine ? 1 : nil)
            .fixedSize(horizontal: false, vertical: !singleLine)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .scaledFont(.footnote)
        .foregroundStyle(.secondary)
    }

    private var details: some View {
        let text = failure.diagnostics(shownText: message.content)
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: text)
                .scaledFont(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                copyDiagnostics(text)
            } label: {
                Label(
                    copied ? AppLocalization.string("Copied") : AppLocalization.string("Copy"),
                    systemImage: copied ? "checkmark" : "doc.on.doc"
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .scaledFont(.footnote)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func copyDiagnostics(_ text: String) {
        let copiedTitle = AppLocalization.string("Copied")
        Haptics.light()
        UIPasteboard.general.string = text
        copied = true
        UIAccessibility.post(notification: .announcement, argument: copiedTitle)
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    /// Formats `resetAt` as time-only when it falls on the same calendar day
    /// as `now`, and puts time first followed by weekday + date separated by
    /// the locale-neutral interpunct `" · "` on other days so localized
    /// `"Resets at %@"` phrasing never repeats `"at"` (e.g.
    /// `"Resets at 3:30 PM · Sat, Dec 12"`).
    static func formattedResetTime(
        _ resetAt: Date,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = AppLocalization.formattingLocale
    ) -> String {
        let time = resetAt.formatted(
            Date.FormatStyle(
                date: .omitted,
                time: .shortened,
                locale: locale,
                calendar: calendar,
                timeZone: calendar.timeZone
            )
        )
        if calendar.isDate(resetAt, inSameDayAs: now) {
            return time
        }
        let day = resetAt.formatted(
            Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                .weekday(.abbreviated)
                .month(.abbreviated)
                .day()
        )
        return "\(time) · \(day)"
    }

    /// As typing /retry: the reply goes and your last message is sent again.
    private func retry() {
        Haptics.medium()
        Task { _ = await appState.submitComposer(text: "/retry") }
    }

    private var shownText: String {
        if let text = failure.shownText(from: message.content) { return text }
        switch failure.kind {
        case .limit, .busy, .outage, .generic:
            return AppLocalization.string("Try again in a few minutes, or switch to another model.", table: .chat)
        case .budget:
            return AppLocalization.string("It renews when the budget period starts again. An administrator can raise it.", table: .chat)
        case .rejected:
            return AppLocalization.string("Trying again the same way will likely fail. Switch to another model or start a new chat.", table: .chat)
        case .tooLong:
            return AppLocalization.string("Start a new chat, or send /compress to shorten this one.", table: .chat)
        case .noModel:
            return AppLocalization.string("Switch to another model to keep going.", table: .chat)
        case .auth:
            return AppLocalization.string("An administrator needs to check the connection to the model provider.", table: .chat)
        }
    }

    private var title: String {
        switch failure.kind {
        case .limit: return AppLocalization.string("Usage limit reached", table: .chat)
        case .busy: return AppLocalization.string("The model service is busy", table: .chat)
        case .budget: return AppLocalization.string("Model budget used up", table: .chat)
        case .outage: return AppLocalization.string("The model service is having trouble", table: .chat)
        case .rejected: return AppLocalization.string("The model service refused this request", table: .chat)
        case .tooLong: return AppLocalization.string("This chat is too long for the model", table: .chat)
        case .noModel: return AppLocalization.string("This model isn’t available", table: .chat)
        case .auth: return AppLocalization.string("Couldn’t connect to the model service", table: .chat)
        case .generic: return AppLocalization.string("Couldn’t get a reply", table: .chat)
        }
    }

    private var symbol: String {
        switch failure.kind {
        case .limit, .busy: return "hourglass"
        case .budget: return "creditcard"
        case .tooLong: return "text.badge.xmark"
        case .auth: return "key.slash"
        case .noModel: return "cpu"
        default: return "exclamationmark.triangle.fill"
        }
    }

    /// Attention amber for a wait that ends on its own, red for the rest.
    private var tint: Color {
        switch failure.kind {
        case .limit, .busy, .budget: return .conduitAttention
        default: return .red
        }
    }
}
