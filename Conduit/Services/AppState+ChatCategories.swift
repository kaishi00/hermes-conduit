//
//  AppState+ChatCategories.swift
//  Conduit
//
//  Filing chats under categories (ChatCategories, issue 3658): kept per
//  dashboard and synced as `chats.categories`, since Hermes has no field
//  for it on a chat. A row is found under its own profile, so All's rows
//  from every profile file into the same headings.
//

import Foundation

/// The name asked for by a chat's New Category… or a heading's Rename…,
/// a heading's Delete Category, or Manage Categories…, presented from RootView.
enum ChatCategoryPrompt: Identifiable, Equatable {
    /// A new category, filing the chat whose menu asked.
    case new(SessionSummary)
    case rename(String)
    case delete(String)
    case manage

    var id: String {
        switch self {
        case .new(let session): return "new|\(session.id)"
        case .rename(let name): return "rename|\(name)"
        case .delete(let name): return "delete|\(name)"
        case .manage: return "manage"
        }
    }
}

extension AppState {
    /// The chats' categories for Sync across devices.
    var chatCategoriesSlot: SyncedPreferenceSlot {
        SyncedPreferenceSlot(
            key: ChatCategories.syncKey,
            read: { [weak self] in self?.chatCategories.value },
            write: { [weak self] value in
                self?.setChatCategories(ChatCategories(value: value))
            }
        )
    }

    /// Saves the chats' categories, set here or from Sync across devices.
    func setChatCategories(_ categories: ChatCategories) {
        guard categories != chatCategories else { return }
        chatCategories = categories
        categories.save(to: defaults, scope: dashboardListsScope)
    }

    /// The profile key a row's filings are kept under: the one already
    /// kept that names its profile in any case, else its own.
    private func chatCategoryProfile(_ profile: String) -> String {
        Self.chatCategoryProfile(profile, in: chatCategories)
    }

    static func chatCategoryProfile(_ profile: String, in categories: ChatCategories) -> String {
        categories.chats.keys.first { profilesMatch($0, profile) } ?? profile
    }

    /// Whether a row can be filed: this dashboard's, or another combined
    /// dashboard's, filed on that dashboard (issue 3899). A cron run isn't.
    func canFileChat(_ session: SessionSummary) -> Bool {
        guard session.source != .cron else { return false }
        guard let far = session.combinedDashboardID, far != dashboardIDOnScreen else { return true }
        return isInCombinedGroup(far)
    }

    /// The category a row is filed under: this dashboard's row here, another
    /// combined dashboard's on that dashboard.
    func chatCategory(_ session: SessionSummary) -> String? {
        guard canFileChat(session) else { return nil }
        if let far = farCategoryDashboard(of: session) {
            let categories = chatCategories(forDashboard: far)
            guard !categories.chats.isEmpty else { return nil }
            let owner = farChatMarksRow(session, in: far)
            return categories.name(
                of: SessionPinSync.pinIDs(for: owner.row),
                profile: Self.chatCategoryProfile(owner.profile, in: categories)
            )
        }
        guard !chatCategories.chats.isEmpty else { return nil }
        return chatCategories.name(
            of: SessionPinSync.pinIDs(for: session),
            profile: chatCategoryProfile(rowProfile(session))
        )
    }

    /// Files a row under `name` (nil: takes it out), in its own profile, on
    /// its own dashboard. A pinned chat filed in a category leaves Pinned,
    /// as an Unpin does, and a notice says where it went: the list shows a
    /// chat in one place and Pinned wins, so it would otherwise look as if
    /// nothing happened (Eric, 2026-12-05, desktop#1358). Taking a chat out
    /// of a category never touches its pin.
    func fileChat(_ session: SessionSummary, under name: String?) {
        guard canFileChat(session) else { return }
        if let far = farCategoryDashboard(of: session) {
            fileFarChat(session, in: far, under: name)
            // Another combined dashboard's pin is its host's flag; its
            // toggle answers at once with the write on its way.
            guard let category = BotCategories.clean(name), isSessionPinned(session) else { return }
            toggleSessionPinned(session)
            guard !isSessionPinned(session) else { return }
            noteFiledPinnedChat(session, category: category)
            return
        }
        fileChat(session, profile: rowProfile(session), under: name)
        // Only where Unpin acts (toggleSessionPinned's own guard), so the
        // notice never claims a move that didn't happen.
        guard let category = BotCategories.clean(name),
              isSessionPinned(session),
              sessionBelongsToProfile(session, profile: rowProfile(session)) else { return }
        toggleSessionPinned(session)
        // Another profile's row reads Hermes' flag, which the toggle just
        // cleared on the catalog's copy; this one still carries the old
        // value. A row the saved list keeps only because it was pinned can
        // still read as pinned: say nothing rather than claim a move.
        var after = session
        if rowProfile(session) != activeProfile { after.isPinned = false }
        guard !isSessionPinned(after) else { return }
        noteFiledPinnedChat(session, category: category)
    }

    private func noteFiledPinnedChat(_ session: SessionSummary, category: String) {
        let title = session.title.isEmpty ? session.id : session.title
        showNotice(
            AppLocalization.string("“\(title)” moved from Pinned to \(category).", table: .chat),
            systemImage: "folder"
        )
    }

    func fileChat(_ session: SessionSummary, profile: String, under name: String?) {
        setChatCategories(chatCategories.filing(
            SessionPinSync.pinIDs(for: session),
            pinID: SessionPinSync.pinID(for: session),
            profile: chatCategoryProfile(profile),
            under: name
        ))
    }

    /// Changes the categories kept for `dashboardID`: the ones in use when
    /// it's the dashboard on screen, else its saved ones, so a delete
    /// answered after a switch, or run on another combined dashboard's
    /// runtime, still leaves the dashboard it happened on.
    func changeChatCategories(on dashboardID: UUID?, _ change: @escaping (ChatCategories) -> ChatCategories) {
        let scope = Self.dashboardPreferenceBucket(dashboardID)
        guard scope != Self.dashboardPreferenceBucket(dashboardIDOnScreen) else {
            let changed = change(chatCategories)
            guard changed != chatCategories else { return }
            chatCategories = changed
            changed.save(to: defaults, scope: scope)
            return
        }
        guard let dashboardID else {
            let kept = ChatCategories(defaults: defaults, scope: scope)
            let changed = change(kept)
            if changed != kept { changed.save(to: defaults, scope: scope) }
            return
        }
        changeFarChatCategories(dashboardID, change)
    }

    /// A deleted chat of `dashboardID`'s leaves its heading there.
    func unfileDeletedChat(_ session: SessionSummary, profile: String, in dashboardID: UUID?) {
        var row = session
        row.combinedDashboardID = nil
        changeChatCategories(on: dashboardID) { categories in
            let key = categories.chats.keys.first { Self.profilesMatch($0, profile) } ?? profile
            return categories.filing(
                SessionPinSync.pinIDs(for: row),
                pinID: SessionPinSync.pinID(for: row),
                profile: key,
                under: nil
            )
        }
    }

    /// Renames a category on every chat it holds, in every profile and on
    /// every dashboard the list files (issue 3899); it keeps its heading's
    /// place.
    func renameChatCategory(_ old: String, to new: String) {
        guard let new = BotCategories.clean(new), new != old else { return }
        // A folded heading stays folded under its new name.
        let folded = UserDefaults.standard.string(forKey: ChatCategories.foldedKey) ?? ""
        UserDefaults.standard.set(BotCategories.refolding(folded, old, to: new), forKey: ChatCategories.foldedKey)
        changeListedChatCategories { $0.refiling(old, to: new) }
    }

    /// Deletes a category: its chats go back to their day sections, on
    /// every dashboard the list files.
    func deleteChatCategory(_ name: String) {
        changeListedChatCategories { $0.refiling(name, to: nil) }
    }

    /// A heading moved one place among the `shown` ones, on every dashboard
    /// the list files, so each lists its headings in the order seen here.
    func moveChatCategory(_ name: String, by step: Int, shown: [String]) {
        changeListedChatCategories { $0.moving(name, by: step, shown: shown) }
    }
}
