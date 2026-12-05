//
//  BotCategoryViews.swift
//  Conduit
//
//  Bots Home's category headings (BotCategories; Eric, 2026-11-27, option
//  A): each category a heading over its own bots, Other last. A tap folds
//  it, and a folded one shows its faces small and the count of what its
//  bots wait on you for, so no question hides behind a fold. Its long press
//  renames, moves or deletes it; a bot dropped on it files there. A bot's
//  menu files it from its Category submenu, and so does a group chat's,
//  which then shows under the heading after its bots.
//

import SwiftUI
import UniformTypeIdentifiers

/// One category's heading on Bots Home.
struct BotCategoryHeading: View {
    let section: BotCategorySection<CombinedBotsHomeItem>
    let folded: Bool
    /// Its group chats, counted with its bots.
    var roomCount = 0
    let onToggle: () -> Void
    /// Nil for Other, which has no menu.
    var onRename: (() -> Void)?
    var onMoveEarlier: (() -> Void)?
    var onMoveLater: (() -> Void)?
    var onDelete: (() -> Void)?
    /// A bot dropped on the heading (its drag's name or key).
    let onDropBot: (String) -> Bool
    /// A group chat's tile dropped on the heading (its room id).
    var onDropRoom: ((String) -> Bool)?
    /// Re-drawn as the bots' waits change.
    @ObservedObject var work: BotWorkStore
    @ObservedObject var needsYou: NeedsYouStore

    @EnvironmentObject private var updates: V2ShownUpdates
    private var appState: AppState { updates.appState }
    @State private var isTargeted = false

    private var title: String { section.name ?? AppLocalization.string("Other") }

    /// What its bots wait on you for, counted while it's folded.
    private var waiting: Int {
        section.items.reduce(0) { sum, item in
            if case .needsYou(let count) = appState.botsHomeStatus(item) { return sum + count }
            return sum
        }
    }

    private var hasMenu: Bool {
        onRename != nil || onMoveEarlier != nil || onMoveLater != nil || onDelete != nil
    }

    var body: some View {
        let waiting = folded ? waiting : 0
        HStack(spacing: 4) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    Image(systemName: folded ? "chevron.right" : "chevron.down")
                        .scaledFont(.caption.weight(.semibold))
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text(verbatim: title)
                        .lineLimit(1)
                    Text(verbatim: String(section.items.count + roomCount))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 8)
                    if folded {
                        faces
                        if waiting > 0 {
                            Text(verbatim: String(waiting))
                                .scaledFont(.caption2.weight(.bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 6)
                                .frame(minWidth: 20, minHeight: 20)
                                .background(Capsule().fill(Color.orange))
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.leading, 6)
                .padding(.trailing, hasMenu ? 2 : 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(verbatim: [
                folded ? AppLocalization.string("Collapsed") : AppLocalization.string("Expanded"),
                waiting > 0 ? AppLocalization.string("Needs you") : "",
            ].filter { !$0.isEmpty }.joined(separator: ", ")))
            .accessibilityAddTraits(.isHeader)
            .accessibilityActions { menu }

            if hasMenu {
                Menu {
                    menu
                } label: {
                    Image(systemName: "ellipsis")
                        .scaledFont(.footnote.weight(.semibold))
                        .conduitFixedGlyph()
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: title) + Text(verbatim: ", ") + Text(AppLocalization.string("More")))
                .accessibilityIdentifier("bots.category.more.\(section.id)")
            }
        }
        .scaledFont(.footnote.weight(.semibold))
        .textCase(.uppercase)
        .foregroundStyle(isTargeted ? Color.accentColor : .secondary)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isTargeted ? Color.accentColor.opacity(0.14) : .clear)
        )
        .contextMenu { menu }
        .onDrop(of: [UTType.text], delegate: CategoryHeadingDrop(
            bot: LiftedBotDrop(
                entered: { isTargeted = true },
                exited: { isTargeted = false },
                perform: { dragged in
                    isTargeted = false
                    return onDropBot(dragged)
                }
            ),
            entered: { isTargeted = true },
            exited: { isTargeted = false },
            room: onDropRoom
        ))
    }

    /// Up to four of its bots' faces, small, overlapping.
    private var faces: some View {
        HStack(spacing: -6) {
            ForEach(section.items.prefix(4)) { item in
                BotFaceShape()
                    .fill(color(item))
                    .frame(width: 18, height: 18)
                    .overlay(BotFaceShape().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
            }
        }
        .accessibilityHidden(true)
    }

    private func color(_ item: CombinedBotsHomeItem) -> Color {
        switch item.kind {
        case .own(let bot): return appState.botColor(bot)
        case .other(let bot, let section): return section.color(bot)
        }
    }

    @ViewBuilder
    private var menu: some View {
        if let onRename {
            Button(action: onRename) {
                Label(AppLocalization.string("Rename…"), systemImage: "pencil")
            }
        }
        if let onMoveEarlier {
            Button(action: onMoveEarlier) {
                Label(AppLocalization.string("Move Earlier"), systemImage: "arrow.up")
            }
        }
        if let onMoveLater {
            Button(action: onMoveLater) {
                Label(AppLocalization.string("Move Later"), systemImage: "arrow.down")
            }
        }
        if let onDelete {
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label(AppLocalization.string("Delete Category"), systemImage: "trash")
            }
        }
    }
}

/// A heading's drop: a bot as LiftedBotDrop takes it, or a group chat's
/// tile, which LiftedBotDrop refuses, when rooms can be filed here.
struct CategoryHeadingDrop: DropDelegate {
    let bot: LiftedBotDrop
    let entered: () -> Void
    let exited: () -> Void
    let room: ((String) -> Bool)?

    private var liftedRoom: String? { room == nil ? nil : RoomDragPayload.lifted }

    func validateDrop(info: DropInfo) -> Bool {
        liftedRoom != nil || bot.validateDrop(info: info)
    }

    func dropEntered(info: DropInfo) {
        if liftedRoom != nil { entered() } else { bot.dropEntered(info: info) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard liftedRoom != nil else { return bot.dropUpdated(info: info) }
        RoomDragPayload.seen()
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if liftedRoom != nil { exited() } else { bot.dropExited(info: info) }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let roomID = liftedRoom, let room else { return bot.performDrop(info: info) }
        // Read before clearing: clearing the payload ends its live drag.
        let live = RoomDragPayload.isLive
        RoomDragPayload.lifted = nil
        exited()
        if live { return room(roomID) }
        // Past its item, the tile in hand is only a guess: read the drop's
        // own text, so a foreign drop never borrows the room (RoomTileDrop).
        guard let provider = info.itemProviders(for: [UTType.text]).first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, let dropped = RoomDragPayload.roomID(from: text) else { return }
            DispatchQueue.main.async { _ = room(dropped) }
        }
        return true
    }
}

/// A bot's or chat's Category submenu: the categories, New Category…,
/// Remove from Category for a filed item, and Manage Categories… when any
/// category exists (issue 3939).
struct BotCategoryMenu: View {
    let current: String?
    let names: [String]
    let onFile: (String?) -> Void
    let onNew: () -> Void
    var onManage: (() -> Void)? = nil

    var body: some View {
        Menu {
            ForEach(names, id: \.self) { name in
                Button {
                    onFile(name)
                } label: {
                    if BotCategories.same(current, name) {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(verbatim: name)
                    }
                }
            }
            Button(action: onNew) {
                Label(AppLocalization.string("New Category…"), systemImage: "folder.badge.plus")
            }
            if current != nil {
                Button {
                    onFile(nil)
                } label: {
                    Label(AppLocalization.string("Remove from Category"), systemImage: "folder.badge.minus")
                }
            }
            if let onManage, !names.isEmpty {
                Divider()
                Button(action: onManage) {
                    Label(AppLocalization.string("Manage Categories…"), systemImage: "folder.badge.gearshape")
                }
            }
        } label: {
            Label(AppLocalization.string("Category"), systemImage: "folder")
        }
    }
}

/// Rename and delete categories in one sheet, reached from Category ›
/// Manage Categories… (issue 3939): covers categories with no visible
/// heading in the list too (pinned-only chats, archived chats, another
/// profile, or while grouped by profile).
struct ManageCategoriesSheet: View {
    let names: [String]
    let deleteMessage: String
    let onRename: (String, String) async -> String?
    let onDelete: (String) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var renaming: String?
    @State private var draft = ""
    @State private var deleting: String?
    @State private var busy = false
    @State private var errorNotice: String?

    var body: some View {
        NavigationStack {
            ConduitList {
                if let errorNotice {
                    Section {
                        Text(errorNotice)
                            .scaledFont(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                if names.isEmpty {
                    Section {
                        Text(AppLocalization.string("No categories yet."))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        ForEach(names, id: \.self) { name in
                            HStack(spacing: 12) {
                                Image(systemName: "folder")
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                Text(verbatim: name)
                                    .scaledFont(.body)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Button {
                                    draft = name
                                    renaming = name
                                } label: {
                                    Image(systemName: "pencil")
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(busy)
                                .accessibilityLabel(Text(AppLocalization.string("Rename")) + Text(verbatim: " \(name)"))
                                Button(role: .destructive) {
                                    deleting = name
                                } label: {
                                    Image(systemName: "trash")
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(busy)
                                .accessibilityLabel(Text(AppLocalization.string("Delete")) + Text(verbatim: " \(name)"))
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    deleting = name
                                } label: {
                                    Label(AppLocalization.string("Delete"), systemImage: "trash")
                                }
                                .disabled(busy)
                                Button {
                                    draft = name
                                    renaming = name
                                } label: {
                                    Label(AppLocalization.string("Rename"), systemImage: "pencil")
                                }
                                .tint(.accentColor)
                                .disabled(busy)
                            }
                        }
                    }
                }
            }
            .navigationTitle(AppLocalization.string("Manage Categories"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                        .disabled(busy)
                }
            }
            .alert(
                AppLocalization.string("Rename Category"),
                isPresented: Binding(
                    get: { renaming != nil },
                    set: { if !$0 { renaming = nil } }
                ),
                presenting: renaming
            ) { old in
                TextField(AppLocalization.string("Category name"), text: $draft)
                Button(AppLocalization.string("Cancel"), role: .cancel) {}
                Button(AppLocalization.string("Save")) {
                    let to = draft
                    renaming = nil
                    Task {
                        busy = true
                        errorNotice = await onRename(old, to)
                        busy = false
                    }
                }
                .disabled(BotCategories.clean(draft) == nil)
            }
            .confirmationDialog(
                deleting.map { AppLocalization.string("Delete \($0)?") } ?? "",
                isPresented: Binding(
                    get: { deleting != nil },
                    set: { if !$0 { deleting = nil } }
                ),
                titleVisibility: .visible,
                presenting: deleting
            ) { name in
                Button(AppLocalization.string("Delete Category"), role: .destructive) {
                    deleting = nil
                    Haptics.warning()
                    Task {
                        busy = true
                        errorNotice = await onDelete(name)
                        busy = false
                    }
                }
                Button(AppLocalization.string("Cancel"), role: .cancel) {}
            } message: { _ in
                Text(verbatim: deleteMessage)
            }
        }
        .interactiveDismissDisabled(busy)
    }
}

/// The name asked for by New Category… and Rename….
enum BotCategoryPrompt: Identifiable {
    /// A new category, filing the bot whose menu asked.
    case new(CombinedBotsHomeItem)
    /// A new category, filing the group chat whose menu asked.
    case newForRoom(String)
    case rename(String)

    var id: String {
        switch self {
        case .new(let item): return "new|\(item.id)"
        case .newForRoom(let roomID): return "room|\(roomID)"
        case .rename(let name): return "rename|\(name)"
        }
    }

    var title: String {
        switch self {
        case .new, .newForRoom: return AppLocalization.string("New Category")
        case .rename: return AppLocalization.string("Rename Category")
        }
    }

    var initialName: String {
        if case .rename(let name) = self { return name }
        return ""
    }
}

extension AppState {
    /// A Bots Home bot's status, as its portrait shows it: this
    /// dashboard's from its work and chats, another combined dashboard's
    /// from what its kept connection read.
    func botsHomeStatus(_ item: CombinedBotsHomeItem) -> BotPortraitStatus {
        switch item.kind {
        case .own(let bot):
            let snapshot = servesBotWorkstreams ? botWork.snapshot(bot.name) : nil
            return .of(snapshot,
                       talkingIn: talkingRooms(of: bot.name).map(\.name),
                       chats: botLiveChats(bot.name, leavingOut: snapshot?.knownSessionIDs ?? []))
        case .other(let bot, let section):
            return combinedBotStatus(bot, in: section.dashboardID)
        }
    }
}
