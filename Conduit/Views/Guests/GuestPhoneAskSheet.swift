//
//  GuestPhoneAskSheet.swift
//  Conduit
//
//  A shared bot wants to read this device for the message just sent (stage
//  6): what goes, where it goes and who can see it, then the guest's answer.
//

import SwiftUI

struct GuestPhoneAskSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject var desk: GuestPhoneDesk
    let question: GuestPhoneDesk.Question

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: GuestPhoneWords.wants(question.ask.kind, bot: question.botName))
                    .scaledFont(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                line(Self.symbol(question.ask.kind), GuestPhoneWords.what(question.ask))
                line("desktopcomputer", GuestPhoneWords.goesTo(question.ownerName))
                line(question.ask.shared ? "person.2" : "lock", GuestPhoneWords.audience(question))
                buttons
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .presentationDetents([.medium, .large])
    }

    private var buttons: some View {
        VStack(spacing: 10) {
            Button { desk.choose(.once, for: question.id) } label: {
                Text(AppLocalization.string("Allow once", table: .rooms)).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("guest.phone.once")
            if question.offersChat {
                Button { desk.choose(.chat, for: question.id) } label: {
                    Text(AppLocalization.string("Allow in this chat", table: .rooms)).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("guest.phone.chat")
            }
            Button { desk.choose(.deny, for: question.id) } label: {
                Text(AppLocalization.string("Don't allow", table: .rooms)).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("guest.phone.deny")
        }
        .controlSize(.large)
    }

    private func line(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol).frame(width: 24).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(verbatim: text).scaledFont(.subheadline).fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func symbol(_ kind: GuestPhoneKind) -> String {
        switch kind {
        case .calendar: return "calendar"
        case .reminders: return "checklist"
        case .location: return "location"
        }
    }
}

/// Shows an ask over whatever is on screen: a chat, a call or a shared draft. Closed any other way
/// than by its buttons, it's a no.
struct GuestPhoneAskHost: ViewModifier {
    @ObservedObject var appState: AppState
    @ObservedObject var desk: GuestPhoneDesk
    let isPrimaryWindow: Bool

    private var shows: Bool { isPrimaryWindow && !appState.guestSharesWait }

    func body(content: Content) -> some View {
        content.sheetAboveAll(item: Binding(get: { shows ? desk.question : nil },
                                            set: { if $0 == nil, shows, let open = desk.question { desk.choose(.deny, for: open.id) } }),
                              preferredColorScheme: appState.themePreference.colorScheme) { question in
            GuestPhoneAskSheet(desk: desk, question: question)
        }
    }
}
