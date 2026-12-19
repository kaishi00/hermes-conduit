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

    var body: some View {
        List {
            ForEach(app.joined) { access in
                if let session = app.session(ownerInbox: access.ownerInbox) {
                    GuestOwnerSection(session: session)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle(Text(AppLocalization.string("Shared bots", table: .rooms)))
    }
}

/// One owner's bots and the chosen bot's chats.
struct GuestOwnerSection: View {
    @ObservedObject var session: GuestSession
    @State private var bot: GuestBot?
    @State private var chats: [GuestChatRow] = []
    @State private var failed: String?
    @State private var newChat = false

    /// The picked bot while the owner still shares it, else their first.
    private var chosen: GuestBot? {
        bot.flatMap { picked in session.access.bots.first { $0.id == picked.id } } ?? session.access.bots.first
    }

    var body: some View {
        Section {
            GuestBotFaces(bots: session.access.bots, size: 48, selected: chosen?.id) { picked in
                bot = picked
            }
            .listRowBackground(Color.clear)
            if let chosen {
                Button {
                    newChat = true
                } label: {
                    Label(AppLocalization.string("New chat"), systemImage: "square.and.pencil")
                }
                .accessibilityIdentifier("guest.new-chat")
                ForEach(chats) { row in
                    NavigationLink {
                        GuestChatView(model: GuestChatModel(session: session, bot: chosen, chat: row.id, isShared: !row.mine))
                    } label: {
                        GuestChatRowView(row: row, session: session)
                    }
                }
                if let failed {
                    Text(verbatim: failed).scaledFont(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: String(format: AppLocalization.string("Shared by %@", table: .rooms), session.access.ownerName))
                    .scaledFont(.headline)
                if let chosen {
                    Text(verbatim: String(format: AppLocalization.string("Chats with %@", table: .rooms), chosen.name))
                        .scaledFont(.footnote)
                }
            }
            .textCase(nil)
        }
        .navigationDestination(isPresented: $newChat) {
            if let chosen {
                GuestChatView(model: GuestChatModel(session: session, bot: chosen, chat: nil))
            }
        }
        .task { await session.refreshBots() }
        .task(id: chosen?.id) { await load() }
        .onChange(of: chosen?.id) { _, _ in
            // Another bot's chats: the last one's go at once, not when the new list lands.
            chats = []
            failed = nil
        }
        .onChange(of: newChat) { _, open in
            if !open { Task { await load() } }
        }
    }

    private func load() async {
        guard let chosen else { return }
        do {
            let rows = try await session.chats(bot: chosen.id)
            // A list that lands after another bot was picked is that bot's no longer.
            guard self.chosen?.id == chosen.id else { return }
            chats = rows
            failed = nil
        } catch let error as GuestRequestError {
            guard self.chosen?.id == chosen.id else { return }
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
