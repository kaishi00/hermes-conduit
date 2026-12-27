//
//  GuestPhoneSettingsView.swift
//  Conduit
//
//  Guest settings > What bots can see (stage 6): for each shared bot, a
//  switch for this device's calendar, reminders and location. Each says what
//  it sends, to whom and who can read it before it goes on.
//

import SwiftUI

struct GuestPhoneSettingsView: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @ObservedObject var app: GuestApp
    @ObservedObject var desk: GuestPhoneDesk

    private var owners: [GuestSession] {
        app.joined.filter(\.takesPhone).compactMap { app.session(ownerInbox: $0.ownerInbox) }
    }

    var body: some View {
        Form {
            Section {
                Toggle(AppLocalization.string("Pause for all bots", table: .rooms), isOn: $desk.paused)
                    .accessibilityIdentifier("guest.phone.pause")
            } footer: {
                Text(AppLocalization.string("Everything is off until you turn it on. A bot reads only when you ask it something that needs it, from the device you ask on. Pause keeps your choices and shares nothing.", table: .rooms))
            }
            ForEach(owners, id: \.access.ownerInbox) { session in
                GuestPhoneOwnerSections(session: session, desk: desk, namesOwner: owners.count > 1)
            }
        }
        .navigationTitle(Text(AppLocalization.string("What bots can see", table: .rooms)))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One owner's bots. Its own view, so a switch follows the session's record.
private struct GuestPhoneOwnerSections: View {
    @ObservedObject var session: GuestSession
    @ObservedObject var desk: GuestPhoneDesk
    let namesOwner: Bool

    private struct Asking: Identifiable {
        let bot: GuestBot
        let kind: GuestPhoneKind
        /// Location without asking each time.
        var always = false
        var id: String { bot.id + kind.rawValue + (always ? "+" : "") }
    }

    @State private var asking: Asking?
    @State private var working: Set<String> = []
    @State private var failure: [String: GuestPhoneDesk.TurnOnFailure] = [:]

    var body: some View {
        ForEach(session.access.bots) { bot in
            Section {
                ForEach(GuestPhoneKind.allCases) { kind in
                    toggle(kind, bot)
                }
                if desk.isOn(.location, bot: bot.id, in: session) {
                    Toggle(AppLocalization.string("Always allow location", table: .rooms), isOn: Binding(
                        get: { desk.choices(bot.id, in: session)?.alwaysLocation == true },
                        set: { on in
                            if on { asking = Asking(bot: bot, kind: .location, always: true) } else { desk.setAlwaysLocation(false, bot: bot.id, in: session) }
                        }))
                        .accessibilityLabel(Text(verbatim: AppLocalization.string("Always allow location", table: .rooms) + ", " + whose(bot)))
                }
            } header: {
                Text(verbatim: whose(bot))
            } footer: {
                if let failed = failure[bot.id] { failedText(failed) }
            }
        }
        .task { await desk.recheck(session) }
        .alert(Text(verbatim: asking.map { GuestPhoneWords.title($0.kind, always: $0.always, bot: $0.bot.name) } ?? ""),
               isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { asked in
            Button(AppLocalization.string("Turn on")) { turnOn(asked) }
            Button(AppLocalization.string("Cancel"), role: .cancel) {}
        } message: { asked in
            Text(verbatim: GuestPhoneWords.meaning(asked.kind, always: asked.always, bot: asked.bot.name, owner: session.access.ownerName))
        }
    }

    private func whose(_ bot: GuestBot) -> String { namesOwner ? "\(bot.name) · \(session.access.ownerName)" : bot.name }

    private func toggle(_ kind: GuestPhoneKind, _ bot: GuestBot) -> some View {
        Toggle(GuestPhoneWords.name(kind), isOn: Binding(
            get: { desk.isOn(kind, bot: bot.id, in: session) },
            set: { on in
                failure[bot.id] = nil
                if on { asking = Asking(bot: bot, kind: kind) } else { desk.turnOff(kind, bot: bot.id, in: session) }
            }))
            // The header names the bot for the eye only: each switch says its own to VoiceOver.
            .accessibilityLabel(Text(verbatim: GuestPhoneWords.name(kind) + ", " + whose(bot)))
            .disabled(working.contains(bot.id + kind.rawValue))
            .accessibilityIdentifier("guest.phone.\(kind.rawValue).\(bot.id)")
    }

    @ViewBuilder
    private func failedText(_ failed: GuestPhoneDesk.TurnOnFailure) -> some View {
        switch failed {
        case .notAllowed:
            VStack(alignment: .leading, spacing: 6) {
                Text(AppLocalization.string("iOS doesn't let Conduit read this. You can allow it for Conduit in the Settings app.", table: .rooms))
                Button(AppLocalization.string("Open Settings")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .scaledFont(.footnote)
            }
        case .unreachable:
            Text(verbatim: String(format: AppLocalization.string("Couldn't reach %@'s Hermes. Check your connection and try again.", table: .rooms), session.access.ownerName))
        }
    }

    private func turnOn(_ asked: Asking) {
        if asked.always { return desk.setAlwaysLocation(true, bot: asked.bot.id, in: session) }
        let key = asked.bot.id + asked.kind.rawValue
        guard working.insert(key).inserted else { return }
        Task {
            failure[asked.bot.id] = await desk.turnOn(asked.kind, bot: asked.bot.id, in: session)
            working.remove(key)
        }
    }
}

/// What the switches and the sheet say.
enum GuestPhoneWords {
    static func name(_ kind: GuestPhoneKind) -> String {
        switch kind {
        case .calendar: return AppLocalization.string("Calendar")
        case .reminders: return AppLocalization.string("Reminders")
        case .location: return AppLocalization.string("Location")
        }
    }

    static func title(_ kind: GuestPhoneKind, always: Bool, bot: String) -> String {
        if always { return String(format: AppLocalization.string("Always let %@ see your location?", table: .rooms), bot) }
        switch kind {
        case .calendar: return String(format: AppLocalization.string("Let %@ read your calendar?", table: .rooms), bot)
        case .reminders: return String(format: AppLocalization.string("Let %@ read your reminders?", table: .rooms), bot)
        case .location: return String(format: AppLocalization.string("Let %@ see your location?", table: .rooms), bot)
        }
    }

    static func meaning(_ kind: GuestPhoneKind, always: Bool, bot: String, owner: String) -> String {
        let what: String
        if always {
            what = AppLocalization.string("Your location then goes without asking you each time, whenever you ask %@ something that needs it.", table: .rooms)
        } else {
            switch kind {
            case .calendar: what = AppLocalization.string("When you ask %@ something that needs it, this device sends the titles, times and places of your events on those days.", table: .rooms)
            case .reminders: what = AppLocalization.string("When you ask %@ something that needs it, this device sends the titles and due times of your open reminders in Apple's Reminders app.", table: .rooms)
            case .location: what = AppLocalization.string("When you ask %@ something that needs it, this device sends where you are, to about 100 meters. You're asked each time.", table: .rooms)
            }
        }
        return String(format: what, bot) + "\n\n" + String(format: AppLocalization.string(
            "It goes to %@'s computer and the AI model used there, which another company may run. It stays in the chat, and whoever runs that computer can read it, in Private chats too. In a chat others can see, you're asked first.",
            table: .rooms), owner)
    }

    static func wants(_ kind: GuestPhoneKind, bot: String) -> String {
        switch kind {
        case .calendar: return String(format: AppLocalization.string("%@ wants to read your calendar", table: .rooms), bot)
        case .reminders: return String(format: AppLocalization.string("%@ wants to read your reminders", table: .rooms), bot)
        case .location: return String(format: AppLocalization.string("%@ wants to see your location", table: .rooms), bot)
        }
    }

    /// Exactly what an OK sends.
    static func what(_ ask: GuestPhoneAsk) -> String {
        switch ask.kind {
        case .calendar:
            let first = day(ask.from), last = day(ask.to)
            return ask.from == ask.to
                ? String(format: AppLocalization.string("Your events on %@: titles, times and places", table: .rooms), first)
                : String(format: AppLocalization.string("Your events from %1$@ to %2$@: titles, times and places", table: .rooms), first, last)
        case .reminders:
            guard ask.to != nil else { return AppLocalization.string("Your open reminders: titles and due times", table: .rooms) }
            return String(format: AppLocalization.string("Your open reminders due by %@: titles and due times", table: .rooms), day(ask.to))
        case .location: return AppLocalization.string("Where you are now, to about 100 meters", table: .rooms)
        }
    }

    private static func day(_ text: String?) -> String {
        guard let text, let date = GuestPhoneDays.start(text) else { return text ?? "" }
        return date.formatted(.dateTime.weekday(.wide).day().month(.wide).year().locale(AppLocalization.formattingLocale))
    }

    static func goesTo(_ owner: String) -> String {
        String(format: AppLocalization.string("It goes to %@'s computer and the AI model used there, and stays in this chat.", table: .rooms), owner)
    }

    static func audience(_ question: GuestPhoneDesk.Question) -> String {
        question.ask.shared
            ? String(format: AppLocalization.string("Others can see this chat and its answers: %1$@, and anyone else %2$@ is shared with.", table: .rooms), question.ownerName, question.botName)
            : AppLocalization.string("This chat is Private. Whoever runs that computer can still read it there.", table: .rooms)
    }
}
