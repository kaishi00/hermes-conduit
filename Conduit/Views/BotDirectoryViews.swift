import SwiftUI

/// A bot's Holds in its Bot Overview: what it registered in the bot
/// directory, who can find each entry and how current it is, with Remove
/// and a pick of who can find it. Finding an entry gives a bot nothing; the
/// contents still move only when a bot asks and the owner answers.
struct BotHoldsList: View {
    @EnvironmentObject private var appState: AppState
    let profile: String
    let botName: String
    var farDashboardID: UUID? = nil

    @State private var holds: BotHolds?
    @State private var failure: String?
    @State private var busy: Set<String> = []
    @State private var changes = 0
    @State private var removing: BotHold?
    @State private var picking: BotHold?

    private var client: BotDirectoryClient { appState.botDirectoryClient(on: farDashboardID) }

    var body: some View {
        List {
            Text(AppLocalization.string("What \(botName) told the bot directory it has, keeps or can get, so your other bots know to ask it. Only titles, short descriptions and where things are, never their contents.", table: .bots))
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 4, trailing: 20))
            if let failure {
                Text(failure)
                    .scaledFont(.footnote)
                    .foregroundStyle(Color.conduitAttention)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                if holds == nil {
                    Button(AppLocalization.string("Try again")) { Task { await load() } }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            if let holds {
                if holds.entries.isEmpty {
                    Text(AppLocalization.string("Nothing registered yet. \(botName) adds what it holds when another bot may need it.", table: .bots))
                        .scaledFont(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else {
                    ForEach(holds.entries) { hold in
                        row(hold, bots: holds.bots)
                    }
                    Text(AppLocalization.string("\(String(holds.entries.count)) of \(String(holds.limit))"))
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            } else if failure == nil {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable { await load() }
        .task(id: "\(profile)|\(farDashboardID?.uuidString ?? "")") { await load() }
        .confirmationDialog(
            AppLocalization.string("Remove from the directory?", table: .bots),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible,
            presenting: removing
        ) { hold in
            Button(AppLocalization.string("Remove"), role: .destructive) {
                Task { await remove(hold) }
            }
        } message: { hold in
            Text(AppLocalization.string("Your other bots stop finding “\(hold.title)”. \(botName) keeps whatever it is; it can register it again.", table: .bots))
        }
        .sheet(item: $picking) { hold in
            BotDirectoryBotsPicker(
                title: hold.title,
                bots: (holds?.bots ?? []).filter { !AppState.profilesMatch($0.profile, profile) },
                picked: Set(hold.level == .selected ? hold.levelBots : [])
            ) { bots in
                Task { await setVisibility(hold, BotDirectoryVisibility(level: .selected, bots: bots)) }
            }
        }
        .accessibilityIdentifier("botHolds.list")
    }

    private func row(_ hold: BotHold, bots: [BotDirectoryBot]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(hold.title)
                    .scaledFont(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if busy.contains(hold.id) { ProgressView().controlSize(.small) }
            }
            Text(verbatim: "\(Self.relation(hold.relation)) · \(BotDirectoryCategories.title(hold.category))")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
            if !hold.summary.isEmpty {
                Text(hold.summary)
                    .scaledFont(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            standing(hold)
            if let check = hold.fileCheck {
                Label(check.present
                      ? AppLocalization.string("File there \(check.at.formatted(.relative(presentation: .named).locale(AppLocalization.formattingLocale)))", table: .bots)
                      : AppLocalization.string("File missing \(check.at.formatted(.relative(presentation: .named).locale(AppLocalization.formattingLocale)))", table: .bots),
                      systemImage: check.present ? "doc" : "doc.badge.ellipsis")
                    .scaledFont(.caption)
                    .foregroundStyle(check.present ? Color.secondary : Color.orange)
            }
            visibilityMenu(hold, bots: bots)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsCard(cornerRadius: 16)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { removing = hold } label: {
                Label(AppLocalization.string("Remove"), systemImage: "trash")
            }
        }
        .contextMenu {
            Button(role: .destructive) { removing = hold } label: {
                Label(AppLocalization.string("Remove"), systemImage: "trash")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: AppLocalization.string("Remove")) { removing = hold }
    }

    @ViewBuilder
    private func standing(_ hold: BotHold) -> some View {
        switch hold.standing {
        case .confirmed(let at):
            Label(AppLocalization.string("Confirmed \(at.formatted(.relative(presentation: .named).locale(AppLocalization.formattingLocale)))", table: .bots),
                  systemImage: "checkmark.seal")
                .scaledFont(.caption)
                .foregroundStyle(.green)
        case .needsConfirmation(let since):
            Label(AppLocalization.string("Needs confirmation, last confirmed \(since.formatted(.relative(presentation: .named).locale(AppLocalization.formattingLocale)))", table: .bots),
                  systemImage: "clock.badge.questionmark")
                .scaledFont(.caption)
                .foregroundStyle(.orange)
        case .noLongerHeld:
            Label(AppLocalization.string("\(botName) said it no longer has this", table: .bots), systemImage: "xmark.seal")
                .scaledFont(.caption)
                .foregroundStyle(.orange)
        case .moved(let to):
            Label(to.map { AppLocalization.string("\(botName) said it moved to \($0)", table: .bots) }
                  ?? AppLocalization.string("\(botName) said it moved", table: .bots),
                  systemImage: "arrow.right.circle")
                .scaledFont(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func visibilityMenu(_ hold: BotHold, bots: [BotDirectoryBot]) -> some View {
        Menu {
            Button {
                Task { await setVisibility(hold, BotDirectoryVisibility(level: .category)) }
            } label: {
                choice(AppLocalization.string("As its category", table: .bots), on: hold.own.level == .category)
            }
            Button {
                Task { await setVisibility(hold, BotDirectoryVisibility(level: .private)) }
            } label: {
                choice(BotDirectoryLevel.private.title, on: hold.own.level == .private)
            }
            Button { picking = hold } label: {
                choice(AppLocalization.string("Selected bots…", table: .bots), on: hold.own.level == .selected)
            }
            Button {
                Task { await setVisibility(hold, BotDirectoryVisibility(level: .myBots)) }
            } label: {
                choice(BotDirectoryLevel.myBots.title, on: hold.own.level == .myBots)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: hold.level == .private ? "lock" : "person.2")
                Text(AppLocalization.string("Found by: \(Self.foundBy(hold, bots: bots))", table: .bots))
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
            }
            .scaledFont(.caption.weight(.medium))
        }
        .disabled(busy.contains(hold.id))
        .accessibilityIdentifier("botHolds.visibility")
    }

    @ViewBuilder
    private func choice(_ title: String, on: Bool) -> some View {
        if on {
            Label(title, systemImage: "checkmark")
        } else {
            Label { Text(title) } icon: { EmptyView() }
        }
    }

    static func relation(_ relation: BotHold.Relation) -> String {
        switch relation {
        case .has: AppLocalization.string("Has it", table: .bots)
        case .maintains: AppLocalization.string("Keeps it up to date", table: .bots)
        case .canGet: AppLocalization.string("Can get it", table: .bots)
        }
    }

    /// Who finds it now, naming the bots of a Selected bots setting.
    static func foundBy(_ hold: BotHold, bots: [BotDirectoryBot]) -> String {
        guard hold.level == .selected, !hold.levelBots.isEmpty else { return hold.level.title }
        return hold.levelBots.map { profile in bots.first { $0.profile == profile }?.name ?? profile }
            .formatted(.list(type: .and).locale(AppLocalization.formattingLocale))
    }

    private func load() async {
        // A change made while this read was out wins over the list it brings back.
        let started = changes
        do {
            let read = try await client.holds(profile: profile)
            guard changes == started else { return }
            holds = read
            failure = nil
        } catch is CancellationError {
        } catch {
            guard changes == started else { return }
            failure = AppLocalization.string("Couldn't read the bot directory.", table: .bots)
        }
    }

    private func remove(_ hold: BotHold) async {
        busy.insert(hold.id)
        defer { busy.remove(hold.id) }
        do {
            try await client.remove(hold.id, profile: profile)
            changes += 1
            Haptics.light()
            if let current = holds {
                holds = BotHolds(entries: current.entries.filter { $0.id != hold.id }, limit: current.limit,
                                 bots: current.bots)
            }
            failure = nil
        } catch {
            failure = AppLocalization.string("Couldn't remove it. Try again.", table: .bots)
        }
    }

    private func setVisibility(_ hold: BotHold, _ visibility: BotDirectoryVisibility) async {
        busy.insert(hold.id)
        defer { busy.remove(hold.id) }
        do {
            let saved = try await client.setVisibility(hold.id, to: visibility, profile: profile)
            changes += 1
            Haptics.selection()
            if let current = holds {
                holds = BotHolds(entries: current.entries.map { $0.id == saved.id ? saved : $0 }, limit: current.limit,
                                 bots: current.bots)
            }
            failure = nil
        } catch {
            failure = AppLocalization.string("Couldn't change who can find it. Try again.", table: .bots)
        }
    }
}

/// Picks the bots a Selected bots setting lets find an entry or a category.
struct BotDirectoryBotsPicker: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let bots: [BotDirectoryBot]
    @State var picked: Set<String>
    let onSave: ([String]) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(bots) { bot in
                        Button {
                            Haptics.selection()
                            if picked.contains(bot.profile) { picked.remove(bot.profile) } else { picked.insert(bot.profile) }
                        } label: {
                            HStack {
                                Text(bot.name).foregroundStyle(.primary)
                                Spacer()
                                if picked.contains(bot.profile) {
                                    Image(systemName: "checkmark").foregroundStyle(Color.conduitAccent)
                                }
                            }
                        }
                        .accessibilityAddTraits(picked.contains(bot.profile) ? .isSelected : [])
                    }
                } footer: {
                    Text(AppLocalization.string("These bots can find it in the directory. Finding it doesn't give them what it is: they still have to ask.", table: .bots))
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Save")) {
                        onSave(picked.sorted())
                        dismiss()
                    }
                    .disabled(picked.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Settings > Bot directory: who may find each category's entries. Set once
/// per category; a bot can narrow an entry of its own, only you widen.
struct BotDirectorySettingsPage: View {
    @EnvironmentObject private var appState: AppState

    @State private var policy: BotDirectoryPolicy?
    @State private var failure: String?
    @State private var saving: String?
    @State private var picking: BotDirectoryCategory?

    private var client: BotDirectoryClient { appState.botDirectoryClient() }

    var body: some View {
        SettingsDetailContainer(saysScope: true) {
            ConduitSettingsSection(title: AppLocalization.string("Who can find what", table: .bots), symbol: "person.2.badge.key", tint: .conduitAccent) {
                if let policy {
                    ForEach(policy.categories) { category in
                        categoryRow(category, bots: policy.bots)
                    }
                } else if let failure {
                    Text(failure)
                        .scaledFont(.footnote)
                        .foregroundStyle(.orange)
                    Button(AppLocalization.string("Try again")) { Task { await load() } }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
                if policy != nil, let failure {
                    Text(failure)
                        .scaledFont(.caption)
                        .foregroundStyle(.orange)
                }
                Text(AppLocalization.string("Your bots register what they have, keep or can get, so the others know whom to ask. The directory holds titles, short descriptions and where things are, never their contents, and finding an entry gives a bot nothing: it still has to ask the bot that has it. A bot can make one of its entries more private; only you can open one up, here or in a bot's Holds.", table: .bots))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .navigationTitle(AppLocalization.string("Bot directory"))
        .task { await load() }
        .sheet(item: $picking) { category in
            BotDirectoryBotsPicker(title: BotDirectoryCategories.title(category.category),
                                   bots: policy?.bots ?? [], picked: Set(category.bots)) { bots in
                Task { await save(category, .selected, bots: bots) }
            }
        }
    }

    private func categoryRow(_ category: BotDirectoryCategory, bots: [BotDirectoryBot]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ConduitMenuPicker(
                value: category.level.rawValue,
                choices: BotDirectoryLevel.allCases.map { (id: $0.rawValue, title: $0.title) },
                onSelect: { picked in
                    guard let level = BotDirectoryLevel(rawValue: picked) else { return }
                    if level == .selected {
                        picking = category
                    } else if level != category.level {
                        Haptics.selection()
                        Task { await save(category, level, bots: []) }
                    }
                }
            ) {
                HStack(spacing: 6) {
                    Text(BotDirectoryCategories.title(category.category))
                    if category.sensitive {
                        Image(systemName: "lock.fill")
                            .imageScale(.small)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(AppLocalization.string("Sensitive", table: .bots))
                    }
                    if saving == category.category { ProgressView().controlSize(.small) }
                }
            }
            .disabled(saving != nil)
            .accessibilityIdentifier("settings.bot-directory.\(category.category)")
            if category.level == .selected, !category.bots.isEmpty {
                Text(category.bots.map { profile in bots.first { $0.profile == profile }?.name ?? profile }
                    .formatted(.list(type: .and).locale(AppLocalization.formattingLocale)))
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(category.level.caption)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func load() async {
        do {
            policy = try await client.policy(profile: appState.activeProfile)
            failure = nil
        } catch is CancellationError {
        } catch {
            failure = AppLocalization.string("Couldn't read the bot directory.", table: .bots)
        }
    }

    private func save(_ category: BotDirectoryCategory, _ level: BotDirectoryLevel, bots: [String]) async {
        saving = category.category
        defer { saving = nil }
        do {
            let saved = try await client.setPolicy(category.category, to: level, bots: bots, profile: appState.activeProfile)
            policy?.replace(saved)
            failure = nil
        } catch {
            failure = AppLocalization.string("Couldn't save that. Try again.", table: .bots)
        }
    }
}
