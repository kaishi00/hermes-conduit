//
//  SessionStars.swift
//  Conduit
//
//  Starred chats (#757): a working list kept apart from pins. Pins are for
//  the chats opened every day; a star marks one being worked on, and the
//  Chats list's Starred filter lists them. Hermes has no flag for it, so
//  stars stay on this phone, per dashboard and profile, under the conversation's lineage
//  id like a pin, so a compacted chat keeps its star.
//
//  Each star is a record with its last change in epoch milliseconds: an
//  unstarred record is a tombstone that tells other devices (and the
//  host's chat-sync route) to unstar it, rather than looking like this
//  phone never saw it. The old list-only storage format still decodes,
//  with updated_at 0 so the host's newer copy wins on a first sync.
//

import Foundation

struct SessionStars: Equatable {
    static let storageKey = "conduit.starredSessionIdsByProfile.v1"
    private static let tombstoneKey = "conduit.starredSessionIdsByProfile.v1.tombstones"

    private struct StoredRecord: Codable, Equatable {
        var id: String
        var starred: Bool
        var updatedAt: Double

        enum CodingKeys: String, CodingKey {
            case id, starred
            case updatedAt = "updated_at"
        }
    }

    private var recordsByProfile: [String: [StoredRecord]]

    /// One dashboard's stars: `scope` is its bucket
    /// (AppState.dashboardPreferenceBucket), since its chats are its own and
    /// their ids can repeat another host's. Nil reads the phone-wide copy
    /// from before stars were kept per dashboard.
    static func storageKey(scope: String?) -> String {
        scope.map { "\(storageKey).\($0)" } ?? storageKey
    }

    /// Only-tombstone records live here so `storageKey(scope:)` keeps its
    /// old "absent when there are no stars" shape for callers that check it.
    static func tombstoneStorageKey(scope: String?) -> String {
        scope.map { "\(tombstoneKey).\($0)" } ?? tombstoneKey
    }

    var idsByProfile: [String: [String]] {
        var result: [String: [String]] = [:]
        for (profile, records) in recordsByProfile {
            let ids = records.filter(\.starred).map(\.id)
            if !ids.isEmpty { result[profile] = ids }
        }
        return result
    }

    init(idsByProfile: [String: [String]] = [:]) {
        self.recordsByProfile = idsByProfile
            .filter { !$0.value.isEmpty }
            .mapValues { ids in
                var seen = Set<String>()
                return ids.filter { seen.insert($0).inserted }
                    .map { StoredRecord(id: $0, starred: true, updatedAt: 0) }
            }
    }

    private init(recordsByProfile: [String: [StoredRecord]]) {
        self.recordsByProfile = recordsByProfile.filter { !$0.value.isEmpty }
    }

    init(defaults: UserDefaults, scope: String? = nil) {
        var loaded: [String: [StoredRecord]] = [:]
        if let data = defaults.data(forKey: Self.storageKey(scope: scope)),
           let stored = Self.decodeRecords(data) {
            loaded = stored
        }
        if let data = defaults.data(forKey: Self.tombstoneStorageKey(scope: scope)),
           let stored = Self.decodeRecords(data) {
            for (profile, entries) in stored {
                var existing = loaded[profile] ?? []
                for entry in entries {
                    if let index = existing.firstIndex(where: { $0.id == entry.id }) {
                        if entry.updatedAt > existing[index].updatedAt { existing[index] = entry }
                    } else {
                        existing.append(entry)
                    }
                }
                loaded[profile] = existing
            }
        }
        self.init(recordsByProfile: loaded)
    }

    private static func decodeRecords(_ data: Data) -> [String: [StoredRecord]]? {
        let decoder = JSONDecoder()
        if let stored = try? decoder.decode([String: [StoredRecord]].self, from: data) {
            return stored
        }
        if let legacy = try? decoder.decode([String: [String]].self, from: data) {
            return legacy.mapValues { ids in
                ids.map { StoredRecord(id: $0, starred: true, updatedAt: 0) }
            }
        }
        return nil
    }

    func save(to defaults: UserDefaults, scope: String? = nil) {
        let filtered = recordsByProfile.filter { !$0.value.isEmpty }
        let mainKey = Self.storageKey(scope: scope)
        let sidecarKey = Self.tombstoneStorageKey(scope: scope)
        let hasStarred = filtered.values.contains { entries in entries.contains(where: \.starred) }
        if filtered.isEmpty {
            defaults.removeObject(forKey: mainKey)
            defaults.removeObject(forKey: sidecarKey)
        } else if hasStarred {
            if let data = try? JSONEncoder().encode(filtered) {
                defaults.set(data, forKey: mainKey)
            }
            defaults.removeObject(forKey: sidecarKey)
        } else {
            // No visible stars: keep the old key absent and keep the
            // tombstones beside it so they still reach the host.
            defaults.removeObject(forKey: mainKey)
            if let data = try? JSONEncoder().encode(filtered) {
                defaults.set(data, forKey: sidecarKey)
            }
        }
    }

    private static func matchingProfiles(_ profile: String, in records: [String: [StoredRecord]]) -> [String] {
        let wanted = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        return records.keys.filter {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(wanted) == .orderedSame
        }
    }

    func isStarred(_ session: SessionSummary, profile: String) -> Bool {
        let entries: [StoredRecord]
        if let exact = recordsByProfile[profile] {
            entries = exact
        } else if let match = Self.matchingProfiles(profile, in: recordsByProfile).first,
                  let found = recordsByProfile[match] {
            entries = found
        } else {
            return false
        }
        let sessionIDs = SessionPinSync.pinIDs(for: session)
        let relevant = entries.filter { sessionIDs.contains($0.id) }
        guard let newestAt = relevant.map(\.updatedAt).max() else { return false }
        let newest = relevant.filter { $0.updatedAt == newestAt }
        // Newest wins across a chat's old and new ids; a tie (host's copy
        // stands on equal time) reads as unstarred if either side is.
        return newest.allSatisfy(\.starred) && newest.contains(where: \.starred)
    }

    /// Records a star or unstar at `now` (epoch milliseconds). Unstarring
    /// keeps a timestamped unstarred record so the host learns of it.
    mutating func set(_ session: SessionSummary, starred: Bool, profile: String,
                      now: Double = Date().timeIntervalSince1970 * 1000) {
        let sessionIDs = SessionPinSync.pinIDs(for: session)
        let pinID = SessionPinSync.pinID(for: session)
        // Change the bucket reads use: an exact key wins, else the first
        // case-normalized match, else a new exact bucket.
        let bucket = recordsByProfile[profile] != nil
            ? profile
            : (Self.matchingProfiles(profile, in: recordsByProfile).first ?? profile)
        var entries = recordsByProfile[bucket] ?? []
        if starred {
            entries.removeAll { sessionIDs.contains($0.id) }
            entries.append(StoredRecord(id: pinID, starred: true, updatedAt: now))
        } else {
            for index in entries.indices where sessionIDs.contains(entries[index].id) {
                entries[index].starred = false
                entries[index].updatedAt = now
            }
            if let index = entries.firstIndex(where: { $0.id == pinID }) {
                entries[index].starred = false
                entries[index].updatedAt = now
            } else {
                entries.append(StoredRecord(id: pinID, starred: false, updatedAt: now))
            }
        }
        recordsByProfile[bucket] = entries.isEmpty ? nil : entries
    }

    mutating func forget(profile: String) {
        for key in recordsByProfile.keys where Self.matchesProfile(key, profile) {
            recordsByProfile.removeValue(forKey: key)
        }
    }

    /// All of a profile's records, including tombstones, keyed by chat id.
    func sharedChatStarRecords(for profile: String) -> [String: SharedChatSync.StarRecord] {
        var result: [String: SharedChatSync.StarRecord] = [:]
        for key in Self.matchingProfiles(profile, in: recordsByProfile) {
            for entry in recordsByProfile[key] ?? [] {
                if let existing = result[entry.id], existing.updatedAt > entry.updatedAt { continue }
                result[entry.id] = SharedChatSync.StarRecord(starred: entry.starred, updatedAt: entry.updatedAt)
            }
        }
        return result
    }

    /// Folds local records kept under a chat's old ids into its lineage root
    /// before sync reads or compares them, keeping the newest per root.
    func resolvedStarAliases(_ aliases: [String: String], profile: String) -> SessionStars {
        guard !aliases.isEmpty else { return self }
        var copy = self
        for key in Self.matchingProfiles(profile, in: copy.recordsByProfile) {
            guard let entries = copy.recordsByProfile[key] else { continue }
            var byID: [String: StoredRecord] = [:]
            for entry in entries {
                let root = aliases[entry.id] ?? entry.id
                if let existing = byID[root], existing.updatedAt >= entry.updatedAt { continue }
                byID[root] = StoredRecord(id: root, starred: entry.starred, updatedAt: entry.updatedAt)
            }
            copy.recordsByProfile[key] = byID.isEmpty ? nil : Array(byID.values)
        }
        return copy
    }

    /// Takes the host's star records for `profile`; a newer record wins, a
    /// starred one adds its id, and an unstarred one removes it while
    /// keeping the timestamped record so it isn't uploaded back.
    mutating func applySharedChatStarRecords(
        _ host: [String: SharedChatSync.StarRecord],
        profile: String,
        aliases: [String: String] = [:]
    ) {
        let target = Self.matchingProfiles(profile, in: recordsByProfile).first ?? profile
        var entries = recordsByProfile[target] ?? []
        if !aliases.isEmpty {
            var byID: [String: StoredRecord] = [:]
            for entry in entries {
                let root = aliases[entry.id] ?? entry.id
                if let existing = byID[root], existing.updatedAt >= entry.updatedAt { continue }
                byID[root] = StoredRecord(id: root, starred: entry.starred, updatedAt: entry.updatedAt)
            }
            entries = Array(byID.values)
        }
        for (id, remote) in host.sorted(by: { $0.key < $1.key }) {
            if let index = entries.firstIndex(where: { $0.id == id }) {
                let local = entries[index]
                // This device's newer record stays and is uploaded; on an
                // equal timestamp the host's copy stands.
                if local.updatedAt > remote.updatedAt { continue }
                if local.updatedAt == remote.updatedAt, local.starred == remote.starred { continue }
                entries[index] = StoredRecord(id: id, starred: remote.starred, updatedAt: remote.updatedAt)
            } else {
                entries.append(StoredRecord(id: id, starred: remote.starred, updatedAt: remote.updatedAt))
            }
        }
        recordsByProfile[target] = entries.isEmpty ? nil : entries
    }

    mutating func pruneSharedChatStarTombstones(
        hostRecords: [String: SharedChatSync.StarRecord],
        profile: String
    ) {
        for key in Self.matchingProfiles(profile, in: recordsByProfile) {
            guard var entries = recordsByProfile[key] else { continue }
            let before = entries.count
            entries.removeAll { entry in
                guard !entry.starred, let host = hostRecords[entry.id] else { return false }
                return !host.starred && host.updatedAt >= entry.updatedAt
            }
            if entries.count != before {
                recordsByProfile[key] = entries.isEmpty ? nil : entries
            }
        }
    }

    func hasSameRecords(as other: SessionStars) -> Bool {
        recordsByProfile == other.recordsByProfile
    }

    private static func matchesProfile(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(rhs.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }
}
