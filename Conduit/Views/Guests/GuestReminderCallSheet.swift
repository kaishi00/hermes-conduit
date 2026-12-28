import SwiftUI

/// A reminder that calls: who it's from, its words, Answer and Decline, then what became of it.
/// "Reminder" is said throughout: nobody is on the other end.
struct GuestReminderCallSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject var calls: GuestReminderCalls
    let ring: GuestRing
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.dismiss) private var dismiss

    /// The one on screen as it stands: its words can change with the owner's answer.
    private var current: GuestRing { calls.ring?.id == ring.id ? calls.ring ?? ring : ring }

    /// It ended under another sheet (a bot's ask to read this device, say), which SheetAboveAll never takes
    /// down with it. This one is then still there after that: nothing left to answer, only to close.
    private var isOver: Bool { calls.ring?.id != ring.id }

    private var isFinished: Bool {
        guard !isOver else { return true }
        switch calls.phase {
        case .said, .notSaid: return true
        default: return false
        }
    }

    var body: some View {
        VStack(spacing: 18) {
            ScrollView {
                VStack(spacing: 14) {
                    Image(systemName: calls.phase == .speaking && !isOver ? "speaker.wave.2.fill" : "bell.fill")
                        .scaledFont(.largeTitle)
                        .foregroundStyle(Color.conduitAccent)
                        .symbolEffect(.pulse, isActive: calls.phase == .ringing && !isOver && !reduceMotion)
                        .accessibilityHidden(true)
                    Text(verbatim: String(format: AppLocalization.string("Reminder from %@", table: .rooms), current.botName))
                        .scaledFont(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: current.ownerName)
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                    if !current.text.isEmpty, !isOver {
                        Text(verbatim: current.text)
                            .scaledFont(.title2.weight(.medium))
                            .textSelection(.enabled)
                            .accessibilityIdentifier("guest.ring.words")
                    }
                    if let status {
                        Text(verbatim: status)
                            .scaledFont(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("guest.ring.status")
                    }
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .padding(.top, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { controls }
                VStack(spacing: 10) { controls }
            }
            .controlSize(.large)
        }
        .padding(20)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: calls.phase)
        .presentationDetents([.medium, .large])
        // Swiping it away would leave it ringing for nobody: Decline or Answer says which.
        .interactiveDismissDisabled(!isFinished)
        .onAppear { if !isOver { calls.shown() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { calls.left() }
            if phase == .active, !isOver { calls.shown() }
        }
        .onChange(of: calls.phase) { _, _ in
            if let status { UIAccessibility.post(notification: .announcement, argument: status) }
        }
    }

    private var status: String? {
        guard !isOver else { return nil }
        switch calls.phase {
        case .ringing, .said(cut: false): return nil
        case .answering: return AppLocalization.string("Connecting…")
        case .speaking: return AppLocalization.string("Speaking")
        case .said(cut: true): return AppLocalization.string("Some of it may not have been read aloud.", table: .rooms)
        case .notSaid(let why): return why
        }
    }

    @ViewBuilder private var controls: some View {
        if isOver {
            Button { dismiss() } label: { Text(verbatim: AppLocalization.string("Done")).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("guest.ring.done")
        } else {
            answers
        }
    }

    @ViewBuilder private var answers: some View {
        switch calls.phase {
        case .ringing:
            Button(role: .destructive) { calls.decline() } label: {
                Label(AppLocalization.string("Decline"), systemImage: "xmark").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("guest.ring.decline")
            Button { calls.answer() } label: {
                Label(AppLocalization.string("Answer", table: .rooms), systemImage: "speaker.wave.2").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("guest.ring.answer")
        case .answering, .speaking:
            Button { calls.close() } label: { Text(verbatim: AppLocalization.string("Stop")).frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("guest.ring.stop")
        case .said, .notSaid:
            Button { calls.close() } label: { Text(verbatim: AppLocalization.string("Done")).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("guest.ring.done")
        }
    }
}

/// Shows it over the guest app or the full app. Behind a dashboard's sign-in it waits, silent, as a shared
/// chat does (GuestShareHost): its notification rings there meanwhile (GuestReminderCalls.isInUse).
struct GuestRingHost: ViewModifier {
    @ObservedObject var appState: AppState
    @ObservedObject var calls: GuestReminderCalls
    let isPrimaryWindow: Bool

    private var shows: Bool { isPrimaryWindow && !appState.guestSharesWait }

    func body(content: Content) -> some View {
        content.sheetAboveAll(item: Binding(get: { shows ? calls.ring : nil }, set: { if $0 == nil, shows { calls.close() } }),
                              preferredColorScheme: appState.themePreference.colorScheme) { ring in
            GuestReminderCallSheet(calls: calls, ring: ring)
                .id(ring.id)
        }
        .onChange(of: appState.guestSharesWait) { _, waits in if waits { calls.covered() } }
    }
}
