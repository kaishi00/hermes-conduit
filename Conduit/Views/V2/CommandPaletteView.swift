//
//  CommandPaletteView.swift
//  Conduit
//
//  The command palette on iPhone: the round button beside the tab bar, and
//  ⌘K on a hardware keyboard, open this Spotlight-style overlay. Type to
//  find a command, tab, chat or bot; tap a row to go or do.
//

import SwiftUI

struct CommandPaletteView: View {
    @Binding var isShown: Bool
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var tabLayout = V2TabLayoutStore.shared
    @AppStorage(V2ShellPreference.key) private var usesTabs = V2ShellPreference.defaultValue
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .onTapGesture { close() }
                    .accessibilityHidden(true)
                paletteSheet(maxHeight: proxy.size.height * 0.86)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .transition(.opacity)
        .onAppear {
            DispatchQueue.main.async { searchFocused = true }
        }
        .onReceive(KeyboardCommands.paletteRequests) { _ in
            // ⌘K again closes the palette, as ⌘/ closes the shortcut list.
            close()
        }
        .onDisappear {
            KeyboardCommands.paletteShowing = false
        }
    }

    private func paletteSheet(maxHeight: CGFloat) -> some View {
        let results = CommandPaletteSearch.filter(candidates(), query: query)
        return VStack(spacing: 0) {
            Capsule()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 38, height: 5)
                .padding(.top, 8)
                .padding(.bottom, 6)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(AppLocalization.string("Type a command…"), text: $query)
                    .focused($searchFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { if let first = results.first { run(first) } }
                    .accessibilityLabel(AppLocalization.string("Command Palette"))
                Button(AppLocalization.string("Cancel")) { close() }
                    .scaledFont(.body.weight(.semibold))
                    .foregroundStyle(Color.conduitAccent)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if results.isEmpty {
                        Text(AppLocalization.string("No matching commands"))
                            .scaledFont(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 32)
                    } else {
                        ForEach(CommandPaletteGroup.allCases, id: \.self) { group in
                            let rows = results.filter { $0.group == group }
                            if !rows.isEmpty {
                                Text(group.title)
                                    .scaledFont(.caption.weight(.bold))
                                    .textCase(.uppercase)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 18)
                                    .padding(.top, 12)
                                    .padding(.bottom, 4)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(rows) { row in
                                    Button { run(row) } label: { rowLabel(row) }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(Text(row.title))
                                        .accessibilityValue(Text(row.subtitle ?? ""))
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 18)
            }
            .scrollDismissesKeyboard(.never)
        }
        .frame(maxHeight: maxHeight)
        .background(.regularMaterial, in: UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26))
        .overlay {
            UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26)
                .strokeBorder(Color.primary.opacity(0.08))
        }
        .accessibilityAddTraits(.isModal)
    }

    private func rowLabel(_ row: CommandPaletteCandidate) -> some View {
        HStack(spacing: 11) {
            Image(systemName: row.symbol)
                .font(.system(size: 16, weight: .medium))
                .conduitFixedGlyph()
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                    .scaledFont(.body.weight(.medium))
                    .lineLimit(1)
                if let subtitle = row.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let glyph = row.glyph {
                Text(glyph)
                    // Text style: the shortcut glyph, one size, monospaced like a key cap.
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func candidates() -> [CommandPaletteCandidate] {
        var rows: [CommandPaletteCandidate] = []
        if appState.canTapNewChat, !appState.showLogin {
            rows.append(CommandPaletteCandidate(
                id: "new-chat", group: .commands, title: AppLocalization.string("New Chat"),
                keywords: "new chat start", symbol: "square.and.pencil",
                glyph: ConduitKeyboardShortcut.newChat.glyphs))
        }
        rows.append(CommandPaletteCandidate(
            id: "settings", group: .commands, title: AppLocalization.string("Settings"),
            keywords: "settings preferences", symbol: "gearshape",
            glyph: ConduitKeyboardShortcut.settings.glyphs))
        rows.append(CommandPaletteCandidate(
            id: "text-bigger", group: .commands, title: ConduitKeyboardShortcut.biggerText.title,
            keywords: "text size larger zoom", symbol: "textformat.size",
            glyph: ConduitKeyboardShortcut.biggerText.glyphs))
        rows.append(CommandPaletteCandidate(
            id: "text-smaller", group: .commands, title: ConduitKeyboardShortcut.smallerText.title,
            keywords: "text size smaller zoom", symbol: "textformat.size",
            glyph: ConduitKeyboardShortcut.smallerText.glyphs))
        rows.append(CommandPaletteCandidate(
            id: "text-normal", group: .commands, title: ConduitKeyboardShortcut.normalText.title,
            keywords: "text size normal reset", symbol: "textformat.size",
            glyph: ConduitKeyboardShortcut.normalText.glyphs))

        let tabs = usesTabs ? tabLayout.tabs : [.settings]
        for tab in tabs {
            var glyph: String? = nil
            if tab == .settings {
                glyph = ConduitKeyboardShortcut.settings.glyphs
            } else if usesTabs {
                glyph = ConduitKeyboardShortcut.tabGlyphs(tab, in: tabs)
            }
            rows.append(CommandPaletteCandidate(
                id: "tab:\(tab.rawValue)", group: .go, title: tab.title,
                keywords: "go to tab", symbol: tab.symbol, glyph: glyph))
        }

        for session in appState.sessions where !session.isArchived {
            let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            rows.append(CommandPaletteCandidate(
                id: "chat:\(session.id)", group: .chats, title: title,
                subtitle: session.updatedLabel, symbol: "bubble.left"))
        }

        for bot in appState.botRoster {
            let title = (bot.botTitle ?? bot.displayName).trimmingCharacters(in: .whitespacesAndNewlines)
            rows.append(CommandPaletteCandidate(
                id: "bot:\(bot.name)", group: .bots, title: title.isEmpty ? bot.name : title,
                subtitle: AppLocalization.string("Bot"), keywords: "bot \(bot.name)", symbol: "person.2"))
        }
        return rows
    }

    private func run(_ row: CommandPaletteCandidate) {
        close()
        let id = row.id
        if id.hasPrefix("tab:"), let tab = V2Tab(rawValue: String(id.dropFirst("tab:".count))) {
            KeyboardCommands.show(tab)
            return
        }
        if id.hasPrefix("chat:") {
            // The way a Chats row opens: close the list for the open, then open the listed session.
            let sessionId = String(id.dropFirst("chat:".count))
            if let session = appState.sessions.first(where: { $0.id == sessionId }) {
                appState.dismissSidebarDrawer(opening: true)
                appState.openListedSession(session)
            }
            return
        }
        if id.hasPrefix("bot:") {
            // A Bots row opens: mark the bot as opening (which closes the list), then open its chat.
            let name = String(id.dropFirst("bot:".count))
            if let bot = appState.botRoster.first(where: { $0.name == name }) {
                appState.beginOpeningBotChat(bot.name, label: bot.displayLabel)
                Task { @MainActor in _ = await appState.openBotChatFromList(bot) }
            }
            return
        }
        switch id {
        case "new-chat": KeyboardCommands.newChat()
        case "settings": KeyboardCommands.show(.settings)
        case "text-bigger": KeyboardCommands.changeChatTextSize(by: 1)
        case "text-smaller": KeyboardCommands.changeChatTextSize(by: -1)
        case "text-normal": KeyboardCommands.changeChatTextSize(by: 0)
        default: break
        }
    }

    private func close() {
        // Clear before running anything from a row, so its KeyboardCommands call passes nothingInFront.
        KeyboardCommands.paletteShowing = false
        searchFocused = false
        isShown = false
    }
}
