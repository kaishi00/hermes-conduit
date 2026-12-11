//
//  ChatCategories.swift
//  Conduit
//
//  Chat categories (issue 3658): folders the person makes for their chats,
//  such as Home and Work, across every profile on a dashboard, so chats
//  with different bots about the same part of life sit together. With no
//  chat filed the Chats list is as before, newest first by day; once one
//  is, each category is a heading under Pinned, its chats newest first,
//  and the chats in none keep their day sections under it (Eric,
//  2026-12-01: "just group into categories if categories exist"). Every
//  chat active today, filed or not, sits over the headings, which hold
//  the older filed chats, so the list opens on what just happened (Eric,
//  2026-12-05 for unfiled chats, over chips above the list, desktop#1337;
//  2026-12-10 for filed ones, issue 4197). A folded heading,
//  or one past Show more, marks an unread chat and an approval waiting in
//  what it hides (`hiddenMarks`).
//
//  A category is its name, matched in any case, as Bot categories are, and
//  exists while a chat is in it. Hermes keeps no field for it on a chat, so
//  the filing is kept per dashboard, under each chat's profile and pin id
//  (its lineage root, so a compacted chat keeps it), with the headings'
//  order beside it, and synced as `chats.categories`, which Conduit for
//  desktop reads and writes too:
//
//      {"order": ["Work", "Home"], "chats": {"default": {"<pin id>": "Work"}}}
//

import Foundation

struct ChatCategories: Equatable {
    static let storageKey = "conduit.chatCategories.v1"
    static let syncKey = "chats.categories"
    /// Folded headings, by key (BotCategories.key), on this device only.
    static let foldedKey = "conduit.v2.collapsedChatCategories"

    /// The headings' order, by name.
    private(set) var order: BotOrder
    /// Profile to pin id to category name.
    private(set) var chats: [String: [String: String]]

    init(order: BotOrder = BotOrder(), chats: [String: [String: String]] = [:]) {
        self.order = order
        self.chats = chats.filter { !$0.value.isEmpty }
    }

    /// One dashboard's: `scope` is its bucket (AppState.dashboardPreferenceBucket).
    static func storageKey(scope: String?) -> String {
        scope.map { "\(storageKey).\($0)" } ?? storageKey
    }

    /// The copies last agreed with a dashboard's host (issue 3899): what a
    /// change made here is told apart from. One per profile, by its name in
    /// lower case, since the host keeps one copy in each profile (issue 4367).
    static func baseStorageKey(scope: String?) -> String {
        "conduit.chatCategories.base.v2." + (scope ?? "default")
    }

    /// Before issue 4367: one agreed copy per dashboard, whichever profile's
    /// host copy synced last. Only read to tell that this device has agreed
    /// on a copy with the dashboard before.
    static func legacyBaseStorageKey(scope: String?) -> String {
        "conduit.chatCategories.base.v1." + (scope ?? "default")
    }

    /// This device's changes since `base` laid over `host`'s copy: a chat
    /// whose filing differs from `base` takes this device's (filed, moved or
    /// taken out here), every other chat the host's, and the order likewise,
    /// so filings made elsewhere stay.
    static func merging(local: ChatCategories, base: ChatCategories, host: ChatCategories) -> ChatCategories {
        var chats = host.chats
        // One profile spelled two ways here and in `base` is merged once.
        func spelled(_ from: ChatCategories, _ lower: String) -> [String: String] {
            from.chats.keys.sorted().filter { $0.lowercased() == lower }
                .reduce(into: [:]) { filed, profile in filed.merge(from.chats[profile] ?? [:]) { _, later in later } }
        }
        let profiles = local.chats.keys.sorted() + base.chats.keys.sorted()
        for lower in Set(profiles.map { $0.lowercased() }) {
            let mine = spelled(local, lower)
            let was = spelled(base, lower)
            let named = profiles.first { $0.lowercased() == lower } ?? lower
            let key = chats[named] != nil ? named : chats.keys.sorted().first { $0.lowercased() == lower } ?? named
            var filed = chats[key] ?? [:]
            for id in Set(mine.keys).union(was.keys) where mine[id] != was[id] {
                filed[id] = mine[id]
            }
            chats[key] = filed.isEmpty ? nil : filed
        }
        let order = local.order.names != base.order.names ? local.order : host.order
        return ChatCategories(order: order, chats: chats)
    }


    /// From a synced or saved value: names cleaned, blank ones dropped.
    init(value: Any?) {
        guard let object = value as? [String: Any] else {
            self.init()
            return
        }
        var chats: [String: [String: String]] = [:]
        for (profile, filed) in object["chats"] as? [String: Any] ?? [:] where !profile.isEmpty {
            var names: [String: String] = [:]
            for (id, name) in filed as? [String: Any] ?? [:] where !id.isEmpty {
                if let name = BotCategories.clean(name as? String) { names[id] = name }
            }
            if !names.isEmpty { chats[profile] = names }
        }
        let order = (object["order"] as? [Any] ?? []).compactMap { BotCategories.clean($0 as? String) }
        self.init(order: BotOrder(names: order), chats: chats)
    }

    /// The value saved and synced; nil when nothing is filed or ordered.
    var value: [String: Any]? {
        guard !isEmpty else { return nil }
        return ["order": order.names, "chats": chats]
    }

    var isEmpty: Bool { chats.isEmpty && order.isEmpty }

    init(defaults: UserDefaults, scope: String?) {
        self.init(value: defaults.dictionary(forKey: Self.storageKey(scope: scope)))
    }

    func save(to defaults: UserDefaults, scope: String?) {
        let key = Self.storageKey(scope: scope)
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    /// The category a chat is filed under, found by any of its ids.
    func name(of ids: Set<String>, profile: String) -> String? {
        guard let filed = chats[profile] else { return nil }
        for id in ids { if let name = filed[id] { return name } }
        return nil
    }

    /// A chat filed under `name` (nil: taken out), under its pin id, every
    /// other id it was kept under dropped.
    func filing(_ ids: Set<String>, pinID: String, profile: String, under name: String?) -> ChatCategories {
        var filed = chats[profile] ?? [:]
        for id in ids { filed[id] = nil }
        filed[pinID] = BotCategories.clean(name)
        var chats = self.chats
        chats[profile] = filed.isEmpty ? nil : filed
        return ChatCategories(order: order, chats: chats)
    }

    /// Every category a chat is in, in the headings' order (names the order
    /// doesn't hold last, by name): the choices a chat's Category menu offers.
    var names: [String] {
        var seen = Set<String>()
        var names: [String] = []
        for name in chats.values.flatMap(\.values).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending })
        where seen.insert(BotCategories.key(name)).inserted {
            names.append(name)
        }
        return order.arrange(names) { $0 }
    }

    /// The headings for `items` (in list order), each with its items in the
    /// order they came, and the items in no category, in their order. No
    /// headings when nothing is filed: the list then draws as before.
    func sections<Item>(_ items: [Item], category: (Item) -> String?) -> (headings: [BotCategorySection<Item>], unfiled: [Item]) {
        guard !chats.isEmpty else { return ([], items) }
        var names: [String] = []
        var buckets: [String: [Item]] = [:]
        var unfiled: [Item] = []
        for item in items {
            guard let name = BotCategories.clean(category(item)) else {
                unfiled.append(item)
                continue
            }
            let key = BotCategories.key(name)
            if buckets[key] == nil { names.append(name) }
            buckets[key, default: []].append(item)
        }
        let headings = order.arrange(names) { $0 }.map {
            BotCategorySection(name: $0, items: buckets[BotCategories.key($0)] ?? [])
        }
        return (headings, unfiled)
    }

    /// After `name` moves one place (`step` -1 or 1) among the `shown` headings.
    func moving(_ name: String, by step: Int, shown: [String]) -> ChatCategories {
        ChatCategories(order: BotCategories.moving(order, name, by: step, shown: shown), chats: chats)
    }

    /// After a rename (`to`) or a delete (nil) of `old`: every chat it holds,
    /// in every profile, refiled; a renamed heading keeps its place, so one
    /// renamed into another's name joins that one.
    func refiling(_ old: String, to new: String?) -> ChatCategories {
        let new = BotCategories.clean(new)
        var chats = self.chats
        for (profile, filed) in chats {
            var refiled = filed
            for (id, name) in filed where BotCategories.same(name, old) { refiled[id] = new }
            chats[profile] = refiled.isEmpty ? nil : refiled
        }
        var order = self.order
        if let new {
            order = BotCategories.renaming(order, old, to: new)
        } else {
            order = BotOrder(names: order.names.filter { !BotCategories.same($0, old) })
        }
        return ChatCategories(order: order, chats: chats)
    }

    /// Without a profile's filings, kept under its name in any case: a
    /// deleted profile or bot.
    func forgetting(profile: String) -> ChatCategories {
        let name = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        let chats = self.chats.filter {
            $0.key.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(name) != .orderedSame
        }
        return ChatCategories(order: order, chats: chats)
    }

    /// What a heading hides, every chat when folded and else those past
    /// Show more: how many are unread and how many wait on the person, so
    /// a folded heading never hides a reply or an approval.
    /// `key` tells rows apart as the list does: under All, two profiles
    /// can hold chats with the same id.
    static func hiddenMarks<Item>(
        all: [Item],
        shown: [Item],
        collapsed: Bool,
        key: (Item) -> String,
        isUnread: (Item) -> Bool,
        isWaiting: (Item) -> Bool
    ) -> (unreadCount: Int, waitingCount: Int) {
        let listed = Set(shown.map(key))
        let hidden = collapsed ? all : all.filter { !listed.contains(key($0)) }
        return (hidden.filter(isUnread).count, hidden.filter(isWaiting).count)
    }
}
