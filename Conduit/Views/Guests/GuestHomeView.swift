//
//  GuestHomeView.swift
//  Conduit
//
//  Guest home (Home mockup): for each owner, "Shared by Eric", the bots'
//  faces, and the chosen bot's chats with who started each.
//

import SwiftUI

struct GuestHomeView: View {
    @ObservedObject var app: GuestApp
    /// The home a tapped notification opened over the full app (GuestTapHost).
    var isTapScreen = false
    /// The chat a section asked to open (New chat), or a notification's.
    @State private var opened: GuestChatOpen?
    /// The bot picked for each owner.
    @State private var picked: [String: GuestBot] = [:]
    /// Each owner's chats as last read, for who started the one a notification opens.
    @State private var listed: [String: [GuestChatRow]] = [:]
    /// This home has looked for the chat a tap's last one was on.
    @State private var looked = false
    /// The owner's reminders screen the home asked to open.
    @State private var remindersOpen: GuestRemindersOpen?
    /// Goes up as the guest opens or closes a chat or the reminders, so a tapped chat still being looked
    /// for never takes the place of what they did since, one opened and closed again included.
    @State private var moves = 0

    private var openedByGuest: Binding<GuestChatOpen?> {
        Binding(get: { opened }, set: { next in
            if next != opened { moved() }
            opened = next
        })
    }

    private var remindersByGuest: Binding<GuestRemindersOpen?> {
        Binding(get: { remindersOpen }, set: { next in
            if next != remindersOpen { moved() }
            remindersOpen = next
        })
    }

    /// Whatever they do after a tap was taken, closing this home then doesn't bring its chat back.
    private func moved() {
        moves += 1
        app.takenTap = nil
    }

    var body: some View {
        List {
            ForEach(app.joined) { access in
                if let session = app.session(ownerInbox: access.ownerInbox) {
                    GuestOwnerSection(session: session, downloads: app.downloads(for: access.ownerInbox),
                                      bot: $picked[access.ownerInbox], listed: { listed[access.ownerInbox] = $0 },
                                      opened: openedByGuest, remindersOpen: remindersByGuest)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle(Text(AppLocalization.string("Shared bots", table: .rooms)))
        // Not in the sections: the List builds only those near the screen, so another owner's would never hear it.
        .onChange(of: app.openRoute, initial: true) { _, wanted in
            // The tap's home shown again (unlocked, or what was under it closed): back on its chat.
            let again = isTapScreen && !looked ? app.tapScreenChat : nil
            looked = true
            openTapped(wanted ?? again)
        }
        .onChange(of: opened) { _, open in
            guard isTapScreen else { return }
            app.tapScreenOpen = open?.id
            app.tapScreenShown = open.map { app.bound(GuestRoute(owner: $0.ownerInbox, bot: $0.bot.id, chat: $0.chat)) }
            app.tapScreenChat = app.tapScreenShown
        }
        // Here, outside the List: a destination inside its lazy rows breaks the section's layout
        // (SwiftUI's "navigation destination inside a lazy container").
        .onChange(of: app.joined.map(\.ownerInbox)) { _, owners in
            // Its owner revoked or left: back home rather than a blank page.
            if let open = opened, !owners.contains(open.ownerInbox) { opened = nil }
            if let open = remindersOpen, !owners.contains(open.ownerInbox) { remindersOpen = nil }
        }
        .navigationDestination(item: openedByGuest) { open in
            if let session = app.session(ownerInbox: open.ownerInbox) {
                GuestChatView(model: GuestChatModel(session: session, bot: open.bot, chat: open.chat, isShared: open.isShared,
                                                    downloads: app.downloads(for: open.ownerInbox), classic: open.call != nil),
                              call: open.call,
                              named: { chat in
                                  if isTapScreen { app.tapScreenChatNamed(chat, open: open.id) }
                              })
                    // Another chat opened in its place is that one, never the last one's model.
                    .id(open.id)
            }
        }
        .navigationDestination(item: remindersByGuest) { open in
            if let session = app.session(ownerInbox: open.ownerInbox) {
                GuestRemindersView(session: session, botName: open.botName,
                                   downloads: app.downloads(for: open.ownerInbox))
            }
        }
    }

    /// A notification's chat: its bot picked, and the chat opened. One already open stays as it is.
    private func openTapped(_ wanted: GuestRoute?) {
        guard let wanted, app.takesTaps(tapScreen: isTapScreen) else { return }
        app.openRoute = nil
        let tap = app.tapOrder, before = moves
        if isTapScreen { app.tapScreenChat = wanted } else { app.takenTap = (wanted, tap, Date()) }
        Task {
            let place = await app.destination(for: wanted)
            // A newer tap, or the guest opened something else while the owner was asked.
            guard app.tapOrder == tap else { return }
            guard moves == before else {
                // Nothing they opened since is up: unlocking shows the home, not the chat they passed over.
                if isTapScreen, opened == nil { app.tapScreenChat = nil }
                return
            }
            remindersOpen = nil
            guard let place else {
                opened = nil
                if isTapScreen { app.tapScreenChat = nil }
                return
            }
            picked[wanted.owner] = place.bot
            if let open = opened, open.ownerInbox == wanted.owner, open.bot.id == place.bot.id, open.chat == place.chat, open.call == nil { return }
            let shared = GuestOwnerSection.isShared(chat: place.chat, chats: listed[wanted.owner] ?? [],
                                                    arrived: place.session.access.arrivedReminders)
            opened = GuestChatOpen(ownerInbox: wanted.owner, bot: place.bot, chat: place.chat, isShared: shared)
        }
    }
}

/// A chat a guest section opens: a new one (no `chat`) or one by id.
struct GuestChatOpen: Hashable, Identifiable {
    let id = UUID()
    let ownerInbox: String
    let bot: GuestBot
    let chat: String?
    /// Others can post in it. nil: a notification opened it before the owner's list was read, so the chat asks.
    var isShared: Bool? = false
    /// Opened to call the bot.
    var call: GuestCallKind?
}

/// How a guest calls a bot: on this device's own speech, or live with OpenAI on the owner's account.
enum GuestCallKind: Hashable { case classic, live }

/// The owner's reminders screen a guest section opens.
struct GuestRemindersOpen: Hashable, Identifiable {
    let id = UUID()
    let ownerInbox: String
    /// The bot picked on the home, which the list's words name.
    let botName: String
}

/// One owner's bots and the chosen bot's chats.
struct GuestOwnerSection: View {
    @ObservedObject var session: GuestSession
    var downloads: GuestDownloads? = nil
    /// The picked bot, kept by the home: a notification's chat picks its own.
    @Binding var bot: GuestBot?
    /// Told each list of chats as it's read.
    var listed: ([GuestChatRow]) -> Void = { _ in }
    /// The home's open chat: set here, shown by the home.
    var opened: Binding<GuestChatOpen?> = .constant(nil)
    /// The home's open reminders screen: set here, shown by the home.
    var remindersOpen: Binding<GuestRemindersOpen?> = .constant(nil)
    @State private var chats: [GuestChatRow] = []
    @State private var failed: String?
    @State private var openedNew = false
    /// Counts the list's reads: an older one landing late never replaces a newer one's.
    @State private var reads = 0

    /// The picked bot while the owner still shares it, else their first.
    private var chosen: GuestBot? {
        bot.flatMap { picked in session.access.bots.first { $0.id == picked.id } } ?? session.access.bots.first
    }

    var body: some View {
        Section {
            ForEach(session.access.arrivedReminders ?? []) { reminder in
                GuestArrivedReminderCard(reminder: reminder, session: session, downloads: downloads,
                                         openChat: { openArrived(reminder) })
                    .listRowBackground(Color.clear)
            }
            if session.access.bots.isEmpty {
                Text(verbatim: String(format: AppLocalization.string(
                    "No bots are shared with you right now. Ask %@ to share a bot with you, or send a fresh invite.",
                    table: .rooms), session.access.ownerName))
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("guest.home.no-bots")
            } else {
                GuestBotFaces(bots: session.access.bots, size: 48, selected: chosen?.id, downloads: downloads) { picked in
                    bot = picked
                }
                .listRowBackground(Color.clear)
            }
            // With no bot there's nobody to ask for one, and none of theirs is left.
            if session.access.takesReminders, let chosen {
                GuestRemindersHomeRow(session: session, botName: chosen.name, downloads: downloads) {
                    remindersOpen.wrappedValue = GuestRemindersOpen(ownerInbox: session.access.ownerInbox, botName: chosen.name)
                }
            }
            if let chosen {
                Button {
                    opened.wrappedValue = GuestChatOpen(ownerInbox: session.access.ownerInbox, bot: chosen, chat: nil)
                    openedNew = true
                } label: {
                    Label(AppLocalization.string("New chat"), systemImage: "square.and.pencil")
                }
                .accessibilityIdentifier("guest.new-chat")
                Button {
                    opened.wrappedValue = GuestChatOpen(ownerInbox: session.access.ownerInbox, bot: chosen, chat: nil, call: .classic)
                    openedNew = true
                } label: {
                    Label(AppLocalization.string("Call ${profile}").replacingOccurrences(of: "${profile}", with: chosen.name),
                          systemImage: "phone")
                }
                .accessibilityIdentifier("guest.classic")
                if chosen.live == true {
                    Button {
                        opened.wrappedValue = GuestChatOpen(ownerInbox: session.access.ownerInbox, bot: chosen, chat: nil, call: .live)
                        openedNew = true
                    } label: {
                        Label(String(format: AppLocalization.string("Live call with %@", table: .rooms), chosen.name), systemImage: "phone.badge.waveform")
                    }
                    .accessibilityIdentifier("guest.live")
                }
                ForEach(chats) { row in
                    // Through the home's one destination, so a revoked owner's chat closes too.
                    Button {
                        opened.wrappedValue = GuestChatOpen(ownerInbox: session.access.ownerInbox, bot: chosen, chat: row.id,
                                                            isShared: !row.mine)
                    } label: {
                        HStack {
                            GuestChatRowView(row: row, session: session)
                            Image(systemName: "chevron.right")
                                .scaledFont(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if let failed {
                    Text(verbatim: failed).scaledFont(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: String(format: AppLocalization.string("Shared by %@"), session.access.ownerName))
                    .scaledFont(.headline)
                if let chosen {
                    Text(verbatim: String(format: AppLocalization.string("Chats with %@", table: .rooms), chosen.name))
                        .scaledFont(.footnote)
                }
            }
            .textCase(nil)
        }
        .task { await session.refreshBots() }
        .task(id: chosen?.id) { await load() }
        .onChange(of: chosen?.id) { _, _ in
            // Another bot's chats: the last one's go at once, not when the new list lands.
            chats = []
            failed = nil
        }
        // A chat started away from this list (Siri, the share sheet) is on it now.
        .onChange(of: session.acceptedTurns.count) { _, _ in
            // Under an open chat it's read once that closes.
            if opened.wrappedValue == nil { Task { await load() } } else { openedNew = true }
        }
        .onChange(of: opened.wrappedValue == nil) { _, closed in
            // Back from this section's new chat: it's on the list now.
            if closed, openedNew {
                openedNew = false
                Task { await load() }
            }
        }
    }

    /// An arrived reminder's chat: opened when it was also written into one, always one this guest started
    /// (the plugin writes in no other).
    private func openArrived(_ reminder: GuestArrivedReminder) {
        guard let chat = reminder.chat, let bot = session.access.bots.first(where: { $0.id == reminder.bot }) else { return }
        opened.wrappedValue = GuestChatOpen(ownerInbox: session.access.ownerInbox, bot: bot, chat: chat, isShared: false)
    }

    /// Whether others can post in a chat, when it's known here: the owner's list says who started it, and a reminder is
    /// only ever written into a chat this guest started. This device's own turns don't: it writes in shared ones too.
    static func isShared(chat: String, chats: [GuestChatRow], arrived: [GuestArrivedReminder]?) -> Bool? {
        if let row = chats.first(where: { $0.id == chat }) { return !row.mine }
        return (arrived ?? []).contains(where: { $0.chat == chat }) ? false : nil
    }

    private func load() async {
        guard let chosen else { return }
        reads += 1
        let read = reads
        do {
            let rows = try await session.chats(bot: chosen.id)
            // A list that lands after another bot was picked is that bot's no longer.
            guard self.chosen?.id == chosen.id, read == reads else { return }
            chats = rows
            listed(rows)
            failed = nil
        } catch let error as GuestRequestError {
            guard self.chosen?.id == chosen.id, read == reads else { return }
            failed = GuestChatModel.refusal(error.code, bot: chosen.name) ?? String(
                format: AppLocalization.string("Couldn't reach %@'s Hermes. Check your connection and try again.", table: .rooms),
                session.access.ownerName)
        } catch {}
    }
}

struct GuestChatRowView: View {
    let row: GuestChatRow
    let session: GuestSession

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: row.title.isEmpty ? AppLocalization.string("New chat") : row.title)
                    .scaledFont(.body.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Text(row.updatedAt, style: .relative)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Text(verbatim: Self.startedBy(row, owner: session.access.ownerName))
                if !row.mine {
                    Text(verbatim: String(format: AppLocalization.string("Shared with %@", table: .rooms), session.access.ownerName))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.conduitAccent.opacity(0.15), in: Capsule())
                }
            }
            .scaledFont(.caption)
            .foregroundStyle(.secondary)
        }
    }

    /// "Eric started this", "You started this" or "Mei started this".
    static func startedBy(_ row: GuestChatRow, owner: String) -> String {
        if row.mine { return AppLocalization.string("You started this", table: .rooms) }
        switch row.startedBy {
        case .owner: return String(format: AppLocalization.string("%@ started this", table: .rooms), owner)
        case .guest(_, let name): return String(format: AppLocalization.string("%@ started this", table: .rooms), name)
        }
    }
}
