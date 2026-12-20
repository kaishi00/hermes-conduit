import Foundation

struct ComposerDraft: Equatable {
    var text: String
    var attachments: [Attachment]
    /// A whole reply attached with its Quote button (#385).
    var replyReference: ComposerReplyReference? = nil

    static let empty = ComposerDraft(text: "", attachments: [])

    var isEmpty: Bool {
        text.isEmpty && attachments.isEmpty && replyReference == nil
    }
}

/// A draft's chat: its dashboard as well as its profile and id, since two
/// dashboards can share profile names and ids. Drafts stay across a
/// dashboard switch (issue 2702: opening another combined dashboard's bot
/// switches dashboards).
struct ComposerDraftKey: Hashable, Codable {
    static let newConversationSessionID = "new-conversation"

    var dashboard: UUID?
    var profile: String
    var sessionID: String

    init(dashboard: UUID?, profile: String, sessionID: String) {
        self.dashboard = dashboard
        self.profile = profile
        self.sessionID = sessionID
    }

    var isNewConversation: Bool {
        sessionID == Self.newConversationSessionID
    }
}

struct ComposerDraftSubmissionBucket: Equatable {
    let key: ComposerDraftKey
    let generation: UUID?
    let chatID: String?

    init(key: ComposerDraftKey, generation: UUID?, chatID: String? = nil) {
        self.key = key
        self.generation = generation
        self.chatID = chatID
    }
}

extension Notification.Name {
    /// A host sync changed the stored drafts of a dashboard profile.
    static let composerDraftStoreRemoteChange = Notification.Name("composerDraftStoreRemoteChange")
}

/// A clear/send that other devices should see, kept until the host holds
/// it too. `at` is epoch milliseconds.
struct ComposerDraftTombstone: Codable, Equatable {
    let key: ComposerDraftKey
    let chatID: String
    let at: Double
}

@MainActor
final class ComposerDraftStore {
    // Memory only. A model choice follows the same sign-out, server move
    // and unsaved-server boundaries as the words in its empty composer.
    var newChatModels: [ComposerDraftKey: AppState.NewChatModelDraft] = [:]
    private let capacity: Int
    /// Where the drafts are kept between runs, so a quit or iOS stopping
    /// Conduit doesn't lose them (issue 4311). Nil keeps them in memory
    /// only (tests). A chat draft change is written as soon as the change
    /// is done, since it happens when a composer goes away or the app
    /// leaves the screen; a room's words, saved as they're typed, a second
    /// later. `flush` writes them at once.
    private let fileURL: URL?
    private var drafts: [ComposerDraftKey: ComposerDraft] = [:] {
        didSet { scheduleWrite(soon: true) }
    }
    private var order: [ComposerDraftKey] = []
    private var generations: [ComposerDraftKey: UUID] = [:]
    /// When each saved draft's synced content last changed (epoch ms).
    private var updatedAt: [ComposerDraftKey: Double] = [:]
    /// Clears and sends other devices should see, kept under the draft's slot
    /// and the chat's durable id until the host holds them too.
    private struct TombstoneID: Hashable {
        let key: ComposerDraftKey
        let chatID: String
    }
    /// Clears are keyed by chat as well as slot: a reused runtime key can hold
    /// one chat's pending clear beside another chat's clear until both upload.
    private var tombstones: [TombstoneID: ComposerDraftTombstone] = [:]
    /// Called after a local edit or clear changes what is shared with other
    /// devices. Never called while restoring or applying the host's copy.
    var onChange: (@MainActor () -> Void)?
    private let now: () -> Double
    /// The durable id of the chat each draft was saved for, when the list
    /// named one: a key's runtime id can later be handed to another chat
    /// (issue 2782), and the draft stays its own chat's.
    private var owners: [ComposerDraftKey: String] = [:]
    /// How many times `removeAll` ran: a composer loaded before a clear
    /// doesn't put its draft back after it.
    private(set) var clearCount: UInt64 = 0
    /// How many times each dashboard's drafts went on their own (a sign-out
    /// of a dashboard not on screen).
    private var dashboardClearCounts: [UUID: UInt64] = [:]
    /// How many times a server with no saved dashboard had its drafts go
    /// on their own (a switch to a saved dashboard).
    private var unsavedServerClearCount: UInt64 = 0

    /// Unsent room composer words, by dashboard and room (AppState's
    /// `groupRoomDrafts`).
    var roomTexts: [String: String] = [:] {
        // Words dropped (sent, a sign-out, the room gone) are written as
        // soon as the change is done; words typed, a second later.
        didSet { if roomTexts != oldValue { scheduleWrite(soon: roomTexts.count < oldValue.count) } }
    }
    /// A room's staged files, keyed as its words (AppState's
    /// `groupRoomAttachments`).
    var roomFiles: [String: [Attachment]] = [:] {
        didSet { if roomFiles != oldValue { scheduleWrite(soon: true) } }
    }
    private var writeTask: Task<Void, Never>?
    private var writeIsSoon = false
    /// A change the file doesn't hold yet: set by every change, cleared
    /// once a write or removal goes through, so a flush after a failed
    /// write (a full disk) tries again.
    private var unwritten = false
    private var isRestoring = false

    init(capacity: Int = 12, fileURL: URL? = nil, now: (() -> Double)? = nil) {
        self.capacity = max(0, capacity)
        self.fileURL = fileURL
        self.now = now ?? { Date().timeIntervalSince1970 * 1000 }
        restoreFromFile()
    }

    func draft(for key: ComposerDraftKey) -> ComposerDraft {
        guard let draft = drafts[key] else { return .empty }
        touch(key)
        return draft
    }

    /// The draft under `key` without counting the read as a use: for
    /// comparisons and lookups (a send checking what was stored, a handoff
    /// comparing attachments), so reading a draft doesn't reorder the kept
    /// drafts' recency.
    func peek(_ key: ComposerDraftKey) -> ComposerDraft {
        drafts[key] ?? .empty
    }

    /// Saves `draft` under `key`. `owner`, the durable id of the chat it's
    /// for, replaces the one kept; nil keeps it (the same key's chat).
    func save(_ draft: ComposerDraft, for key: ComposerDraftKey, owner: String? = nil) {
        if draft.isEmpty {
            clearDraft(for: key)
            return
        }

        guard capacity > 0 else {
            discardDraft(for: key)
            return
        }

        let previous = drafts[key]
        let previousOwner = owners[key]
        let changed = syncedContentChanged(previous, draft)
        let hadSynced = previous.map(hasSyncedContent) ?? false
        let hasSynced = hasSyncedContent(draft)
        drafts[key] = draft
        if let owner, !owner.isEmpty { owners[key] = owner }
        if changed { updatedAt[key] = now() }
        if hasSynced {
            // New words take back a clear.
            clearTombstones(for: key)
        } else if hadSynced, !key.isNewConversation {
            // Words and quotes all went while an attachment stayed: clear the
            // host's old words too, keeping the attachment here.
            recordTombstone(for: key, chatID: sharedChatID(for: key))
        }
        refreshGeneration(for: key)
        touch(key)
        evictIfNeeded(in: key.dashboard)
        if previous != draft || previousOwner != owners[key] { onChange?() }
    }

    func hasDraft(for key: ComposerDraftKey) -> Bool {
        drafts[key] != nil
    }

    /// The durable id of the chat the draft under `key` was saved for, nil
    /// when the list named none then.
    func owner(of key: ComposerDraftKey) -> String? {
        owners[key]
    }

    func updatedAtOf(_ key: ComposerDraftKey) -> Double? {
        updatedAt[key]
    }

    /// The keys with a draft, most recently used first.
    var keys: [ComposerDraftKey] {
        order.reversed()
    }

    /// A submission that failed goes back into its chat's draft, above
    /// anything typed there since: neither is lost. `owner` is the durable
    /// id of the chat it's for, as `save` takes it.
    func restoreFailedSubmission(_ draft: ComposerDraft, for key: ComposerDraftKey, owner: String? = nil) {
        save(self.draft(for: key).restoring(draft), for: key, owner: owner)
    }

    func migrateDraft(from source: ComposerDraftKey, to destination: ComposerDraftKey) {
        guard source != destination, let draft = drafts[source] else { return }
        let owner = owners[source]
        let stamp = updatedAt[source]
        removeDraftInternally(for: source)
        save(draft, for: destination, owner: owner)
        if let stamp, updatedAt[destination] != stamp {
            updatedAt[destination] = stamp
        }
    }

    /// A draft whose key's runtime id now names another chat goes back
    /// under its own chat's durable id (issue 2782), joined with anything
    /// kept there, so neither chat loses words and the other chat never
    /// shows them.
    func returnDraft(from source: ComposerDraftKey, toOwner owner: String) {
        let destination = ComposerDraftKey(dashboard: source.dashboard, profile: source.profile, sessionID: owner)
        guard source != destination, let draft = drafts[source] else { return }
        let stamp = updatedAt[source]
        let destinationHadDraft = drafts[destination] != nil
        removeDraftInternally(for: source)
        save(self.draft(for: destination).restoring(draft), for: destination, owner: owner)
        if !destinationHadDraft, let stamp, updatedAt[destination] != stamp {
            updatedAt[destination] = stamp
        }
    }

    /// Keeps a local attachment change without restamping shared words or
    /// replacing a newer host copy the field didn't show. Attachments stay on
    /// the device and `sharedChatDraftRecords` leaves them out, so nothing
    /// shared changed here: no `onChange` (a sync round would find nothing
    /// newer to upload), only the file write follows the change.
    func updateAttachments(_ attachments: [Attachment], for key: ComposerDraftKey) {
        guard var kept = drafts[key], kept.attachments != attachments else { return }
        if attachments.isEmpty, !hasSyncedContent(kept) {
            removeDraftInternally(for: key)
            scheduleWrite(soon: true)
            return
        }
        kept.attachments = attachments
        drafts[key] = kept
        scheduleWrite(soon: true)
    }

    /// Records a newly learned durable chat id on a kept draft without
    /// changing its time or treating it as a new edit.
    func updateOwner(_ owner: String?, for key: ComposerDraftKey) {
        guard drafts[key] != nil else { return }
        let next = owner?.isEmpty == false ? owner : nil
        guard owners[key] != next else { return }
        owners[key] = next
        scheduleWrite(soon: true)
        onChange?()
    }

    func submissionBucket(for key: ComposerDraftKey, chatID: String? = nil) -> ComposerDraftSubmissionBucket {
        ComposerDraftSubmissionBucket(key: key, generation: generations[key], chatID: chatID ?? sharedChatID(for: key))
    }

    func removeDraft(for key: ComposerDraftKey) {
        removeDraft(for: key, chatID: sharedChatID(for: key))
    }

    func removeDraft(for key: ComposerDraftKey, chatID: String) {
        removeDraftInternally(for: key)
        guard !key.isNewConversation else { return }
        recordTombstone(for: key, chatID: chatID)
        onChange?()
    }

    func removeDraft(for bucket: ComposerDraftSubmissionBucket) {
        let chatID = bucket.chatID ?? sharedChatID(for: bucket.key)
        if let generation = bucket.generation {
            guard generations[bucket.key] == generation else { return }
            removeDraft(for: bucket.key, chatID: chatID)
            return
        }
        // A fresh send began before the field was ever saved (ordinary typing
        // is saved on leaving or backgrounding): still record the clear so an
        // older host draft goes, unless newer words were saved here since.
        guard !hasDraft(for: bucket.key) else { return }
        removeDraft(for: bucket.key, chatID: chatID)
    }

    /// Removes a draft without recording a clear: moving it to another key
    /// or leaving a composer handoff isn't a user clearing or sending it.
    func discardDraft(for key: ComposerDraftKey) {
        removeDraftInternally(for: key)
    }

    private func removeDraftInternally(for key: ComposerDraftKey) {
        drafts.removeValue(forKey: key)
        generations.removeValue(forKey: key)
        owners.removeValue(forKey: key)
        updatedAt.removeValue(forKey: key)
        order.removeAll { $0 == key }
    }

    /// An empty save clears whatever draft was here; only a draft that had
    /// synced content leaves a tombstone for other devices.
    private func clearDraft(for key: ComposerDraftKey) {
        let previous = drafts[key]
        let chatID = sharedChatID(for: key)
        let hadSyncedContent = previous.map(hasSyncedContent) ?? false
        let hadDraft = previous != nil || updatedAt[key] != nil
        removeDraftInternally(for: key)
        if hadSyncedContent, !key.isNewConversation {
            recordTombstone(for: key, chatID: chatID)
        }
        if hadDraft, !key.isNewConversation { onChange?() }
    }

    /// A sign-out of a dashboard that isn't on screen: its drafts go, the
    /// other dashboards' stay. Only that dashboard's clear count moves, so
    /// the composer on screen still keeps its own.
    func removeDrafts(forDashboard dashboard: UUID) {
        dashboardClearCounts[dashboard, default: 0] &+= 1
        removeDraftsKept(under: dashboard)
    }

    /// The drafts a server with no saved dashboard left go: nothing can
    /// load them once a saved dashboard is in use. Their clear count moves,
    /// so a composer leaving that server doesn't save its draft back.
    func removeUnsavedServerDrafts() {
        unsavedServerClearCount &+= 1
        removeDraftsKept(under: nil)
    }

    private func removeDraftsKept(under dashboard: UUID?) {
        newChatModels = newChatModels.filter { $0.key.dashboard != dashboard }
        var changed = false
        for key in drafts.keys.filter({ $0.dashboard == dashboard }) {
            removeDraftInternally(for: key)
            changed = true
        }
        // Clears recorded for this dashboard go too: its chats are gone from
        // here, and a later host with the same ids must not see old clears.
        for key in tombstones.keys.filter({ $0.key.dashboard == dashboard }) {
            tombstones.removeValue(forKey: key)
            changed = true
        }
        if changed { scheduleWrite(soon: true) }
    }

    /// The clears a draft of `dashboard` has to outlast: every store-wide
    /// one, and its own dashboard's. A send from a dashboard signed out
    /// meanwhile doesn't put its words back, and the dashboard on screen's
    /// composer still keeps its draft (#2708).
    func clearCount(for dashboard: UUID?) -> UInt64 {
        clearCount &+ (dashboard.map { dashboardClearCounts[$0] ?? 0 } ?? unsavedServerClearCount)
    }

    func removeAll() {
        clearCount &+= 1
        newChatModels.removeAll()
        drafts.removeAll()
        generations.removeAll()
        owners.removeAll()
        updatedAt.removeAll()
        tombstones.removeAll()
        order.removeAll()
    }

    private func touch(_ key: ComposerDraftKey) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    /// The cap is each dashboard's: drafts outlive a switch, so one
    /// dashboard's never push out another's (#2708).
    private func evictIfNeeded(in dashboard: UUID?, protecting: (ComposerDraftKey) -> Bool = { _ in false }) {
        var held = order.filter { $0.dashboard == dashboard }
        while held.count > capacity {
            guard let index = held.firstIndex(where: { !protecting($0) }) else { break }
            removeDraftInternally(for: held.remove(at: index))
        }
    }

    private func refreshGeneration(for key: ComposerDraftKey) {
        generations[key] = UUID()
    }

    // MARK: - Shared chat sync

    private func sharedChatID(for key: ComposerDraftKey) -> String {
        if let owner = owners[key], !owner.isEmpty { return owner }
        return key.sessionID
    }

    private func hasSyncedContent(_ draft: ComposerDraft) -> Bool {
        !draft.text.isEmpty || !SharedChatSync.quoteRecords(from: draft).isEmpty
    }

    private func syncedContentChanged(_ previous: ComposerDraft?, _ draft: ComposerDraft) -> Bool {
        guard let previous else { return hasSyncedContent(draft) }
        return previous.text != draft.text
            || SharedChatSync.quoteRecords(from: previous) != SharedChatSync.quoteRecords(from: draft)
    }

    private func recordTombstone(for key: ComposerDraftKey, chatID: String) {
        guard !key.isNewConversation, !chatID.isEmpty else { return }
        for (existingID, existing) in Array(tombstones) where existing.chatID == chatID
            && existing.key.dashboard == key.dashboard
            && AppState.profilesMatch(existing.key.profile, key.profile) {
            tombstones.removeValue(forKey: existingID)
        }
        tombstones[TombstoneID(key: key, chatID: chatID)] = ComposerDraftTombstone(key: key, chatID: chatID, at: now())
        scheduleWrite(soon: true)
    }

    private func removeTombstone(_ tombstone: ComposerDraftTombstone) {
        tombstones.removeValue(forKey: TombstoneID(key: tombstone.key, chatID: tombstone.chatID))
    }

    private func clearTombstones(for key: ComposerDraftKey) {
        let chatID = sharedChatID(for: key)
        var changed = false
        for (tombstoneID, tombstone) in Array(tombstones) {
            // Only the same chat's clear is taken back: a tombstone under a
            // reused runtime key for another chat (its own durable chatID)
            // stays until it reaches the host.
            let sameChat = tombstone.chatID == chatID
                && tombstone.key.dashboard == key.dashboard
                && AppState.profilesMatch(tombstone.key.profile, key.profile)
            if sameChat {
                tombstones.removeValue(forKey: tombstoneID)
                changed = true
            }
        }
        if changed { scheduleWrite(soon: true) }
    }

    /// Whether a draft key takes part in the shared chat sync for a
    /// dashboard and profile.
    private func isSharedChatKey(_ key: ComposerDraftKey, dashboardID: UUID, profile: String) -> Bool {
        key.dashboard == dashboardID && !key.isNewConversation
            && AppState.profilesMatch(key.profile, profile)
    }

    /// This device's drafts and clears for the on-screen dashboard and
    /// profile, keyed by chat id. Empty and attachment-only drafts are not
    /// shared, and neither are new-conversation or dashboard-less keys.
    func sharedChatDraftRecords(dashboardID: UUID?, profile: String) -> [String: SharedChatSync.DraftRecord] {
        guard let dashboardID else { return [:] }
        var records: [String: SharedChatSync.DraftRecord] = [:]
        for (key, draft) in drafts {
            guard isSharedChatKey(key, dashboardID: dashboardID, profile: profile) else { continue }
            let chatID = sharedChatID(for: key)
            guard !chatID.isEmpty else { continue }
            let stamp = updatedAt[key] ?? 0
            guard let record = SharedChatSync.draftRecord(from: draft, updatedAt: stamp) else { continue }
            if tombstones.values.contains(where: { $0.key == key && $0.chatID == chatID && $0.at > stamp }) { continue }
            if let existing = records[chatID], existing.updatedAt > record.updatedAt { continue }
            records[chatID] = record
        }
        for tombstone in tombstones.values {
            let key = tombstone.key
            guard isSharedChatKey(key, dashboardID: dashboardID, profile: profile),
                  !tombstone.chatID.isEmpty else { continue }
            if let existing = records[tombstone.chatID], existing.updatedAt > tombstone.at { continue }
            records[tombstone.chatID] = SharedChatSync.DraftRecord(updatedAt: tombstone.at, cleared: true)
        }
        return records
    }

    /// Applies the host's draft snapshot for the on-screen dashboard and
    /// profile. Newer host entries replace text and quotes while keeping
    /// this device's attachments; a newer cleared entry removes the draft
    /// whole. LRU capacity and generation bookkeeping follow `save`.
    func applySharedChatDraftRecords(
        _ host: [String: SharedChatSync.DraftRecord],
        dashboardID: UUID?,
        profile: String
    ) {
        guard let dashboardID else { return }
        let sorted = host.sorted { lhs, rhs in
            if lhs.value.updatedAt != rhs.value.updatedAt { return lhs.value.updatedAt < rhs.value.updatedAt }
            return lhs.key < rhs.key
        }
        for (chatID, remote) in sorted {
            guard !chatID.isEmpty else { continue }
            let matchingKeys = drafts.keys.filter { key in
                isSharedChatKey(key, dashboardID: dashboardID, profile: profile)
                    && sharedChatID(for: key) == chatID
            }
            let matchingTombstones = tombstones.values.filter { tombstone in
                tombstone.chatID == chatID
                    && isSharedChatKey(tombstone.key, dashboardID: dashboardID, profile: profile)
            }
            let localDraftStamp = matchingKeys.compactMap { updatedAt[$0] }.max()
            let localTombstoneStamp = matchingTombstones.map(\.at).max()
            let localStamp: Double?
            if let localDraftStamp, let localTombstoneStamp {
                localStamp = max(localDraftStamp, localTombstoneStamp)
            } else {
                localStamp = localDraftStamp ?? localTombstoneStamp
            }
            // A local record newer than the host's stays and is uploaded;
            // on an equal timestamp the host's copy stands.
            if let localStamp, localStamp > remote.updatedAt { continue }
            if remote.isCleared {
                for key in matchingKeys {
                    guard let local = drafts[key] else { continue }
                    if local.attachments.isEmpty {
                        discardDraft(for: key)
                        continue
                    }
                    // Staged files never left this device; a remote clear drops
                    // the synced words and quotes but keeps them as an
                    // attachment-only draft, stamped with the clear.
                    let kept = ComposerDraft(text: "", attachments: local.attachments, replyReference: nil)
                    if kept != local {
                        drafts[key] = kept
                        refreshGeneration(for: key)
                        scheduleWrite(soon: true)
                    }
                    if (updatedAt[key] ?? 0) < remote.updatedAt {
                        updatedAt[key] = remote.updatedAt
                        scheduleWrite(soon: true)
                    }
                }
                if !matchingTombstones.isEmpty {
                    for tombstone in matchingTombstones { removeTombstone(tombstone) }
                    scheduleWrite(soon: true)
                }
                continue
            }
            if !remote.hasSyncedContent, matchingKeys.isEmpty { continue }
            let existingKey: ComposerDraftKey
            let existingDraft: ComposerDraft?
            if let key = matchingKeys.first(where: { $0.sessionID == chatID })
                ?? matchingKeys.max(by: { (updatedAt[$0] ?? 0) < (updatedAt[$1] ?? 0) }) {
                existingKey = key
                existingDraft = drafts[key]
            } else {
                existingKey = ComposerDraftKey(dashboard: dashboardID, profile: profile, sessionID: chatID)
                // A draft that already uses this runtime id for another chat
                // (its learned owner differs) must not be overwritten by a
                // host record for the chat that owns the id now.
                if let occupant = owners[existingKey], !occupant.isEmpty, occupant != chatID { continue }
                existingDraft = drafts[existingKey]
            }
            let remoteText = remote.text ?? ""
            let remoteQuotes = remote.quotes ?? []
            let sameSynced = existingDraft.map {
                $0.text == remoteText && SharedChatSync.quoteRecords(from: $0) == remoteQuotes
            } ?? false
            let draft: ComposerDraft
            if sameSynced, let existingDraft {
                draft = existingDraft
            } else {
                draft = SharedChatSync.composerDraft(from: remote, attachments: existingDraft?.attachments ?? [])
            }
            if draft.isEmpty, existingDraft == nil { continue }
            guard capacity > 0 else {
                discardDraft(for: existingKey)
                if !matchingTombstones.isEmpty {
                    for tombstone in matchingTombstones { removeTombstone(tombstone) }
                    scheduleWrite(soon: true)
                }
                continue
            }
            var owner = owners[existingKey]
            if owner == nil, existingDraft == nil { owner = chatID }
            let draftChanged = !sameSynced && existingDraft != draft
            let oldStamp = updatedAt[existingKey]
            if !sameSynced { drafts[existingKey] = draft }
            if let owner, !owner.isEmpty { owners[existingKey] = owner }
            updatedAt[existingKey] = remote.updatedAt
            if !matchingTombstones.isEmpty {
                for tombstone in matchingTombstones { removeTombstone(tombstone) }
                scheduleWrite(soon: true)
            } else if oldStamp != remote.updatedAt {
                scheduleWrite(soon: true)
            }
            // A same-content host echo keeps this device's local quote marks
            // (message id, passage marker) and leaves a send's captured
            // generation alone, so a successful send still removes the draft.
            if draftChanged { refreshGeneration(for: existingKey) }
            touch(existingKey)
        }
        // Host imports evict only drafts the host could give back: keep
        // attachment-only, New Chat, other-profile and not-yet-uploaded
        // drafts out of the quota.
        evictIfNeeded(in: dashboardID) { key in
            guard key.dashboard == dashboardID else { return false }
            if key.profile.caseInsensitiveCompare(profile) != .orderedSame { return true }
            if key.isNewConversation { return true }
            guard let local = drafts[key] else { return false }
            // Files the host can't restore, and files-only drafts, stay put;
            // so does any draft newer than the host record returned here.
            if !local.attachments.isEmpty || !hasSyncedContent(local) { return true }
            guard let record = host[sharedChatID(for: key)] else { return true }
            return (updatedAt[key] ?? 0) > record.updatedAt
        }
        NotificationCenter.default.post(
            name: .composerDraftStoreRemoteChange,
            object: nil,
            userInfo: ["dashboard": dashboardID.uuidString, "profile": profile]
        )
    }

    /// Drops local draft tombstones the host already holds as cleared at
    /// the same or a newer timestamp, after a successful merge.
    func pruneSharedChatDraftTombstones(
        hostRecords: [String: SharedChatSync.DraftRecord],
        dashboardID: UUID?,
        profile: String
    ) {
        guard let dashboardID else { return }
        var changed = false
        for (id, tombstone) in Array(tombstones) {
            guard isSharedChatKey(tombstone.key, dashboardID: dashboardID, profile: profile),
                  let host = hostRecords[tombstone.chatID],
                  host.isCleared, host.updatedAt >= tombstone.at else { continue }
            tombstones.removeValue(forKey: id)
            changed = true
        }
        if changed { scheduleWrite(soon: true) }
    }

    // MARK: Kept between runs

    /// Writes what's waiting now: the app is leaving the screen, and may
    /// be stopped there.
    func flush() {
        guard writeTask != nil || unwritten else { return }
        writeTask?.cancel()
        writeTask = nil
        writeToFile()
    }

    /// One write for a change made of several steps (a save moves the
    /// draft, its owner and its place), after the change is done.
    private func scheduleWrite(soon: Bool) {
        guard fileURL != nil, !isRestoring else { return }
        unwritten = true
        if writeTask != nil, writeIsSoon || !soon { return }
        writeTask?.cancel()
        writeIsSoon = soon
        writeTask = Task { @MainActor [weak self] in
            if !soon { try? await Task.sleep(for: .seconds(1)) }
            guard let self, !Task.isCancelled else { return }
            self.writeTask = nil
            self.writeToFile()
        }
    }

    private func writeToFile() {
        guard let fileURL, !isRestoring else { return }
        // A server with no saved dashboard has no dashboard to keep its
        // chats' ids apart, and its drafts go once a saved one is used.
        let chats = order.compactMap { key -> ComposerDraftFile.Chat? in
            guard key.dashboard != nil, let draft = drafts[key] else { return nil }
            return ComposerDraftFile.Chat(key: key, draft: draft, owner: owners[key], updatedAt: updatedAt[key])
        }
        let savedTombstones = tombstones.values.sorted { lhs, rhs in
            let left = "\(lhs.key.dashboard?.uuidString ?? "")|\(lhs.key.profile)|\(lhs.key.sessionID)"
            let right = "\(rhs.key.dashboard?.uuidString ?? "")|\(rhs.key.profile)|\(rhs.key.sessionID)"
            return left < right
        }
        let file = ComposerDraftFile(
            chats: chats, roomTexts: roomTexts, roomFiles: roomFiles,
            tombstones: savedTombstones.isEmpty ? nil : savedTombstones
        )
        do {
            if file.isEmpty {
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    try FileManager.default.removeItem(at: fileURL)
                }
                unwritten = false
                return
            }
            let data = try JSONEncoder().encode(file)
            let folder = fileURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var folderURL = folder
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? folderURL.setResourceValues(values)
            }
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            unwritten = false
        } catch {
            // The drafts are still in memory for this run, and the next
            // change or the next time the app leaves the screen tries again.
        }
    }

    private func restoreFromFile() {
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL),
              let file = try? JSONDecoder().decode(ComposerDraftFile.self, from: data) else { return }
        isRestoring = true
        defer { isRestoring = false }
        for chat in file.chats {
            var draft = chat.draft
            draft.attachments = draft.attachments.compactMap(Self.stagedFileStillThere)
            guard !draft.isEmpty, drafts[chat.key] == nil else { continue }
            drafts[chat.key] = draft
            updatedAt[chat.key] = chat.updatedAt ?? 0
            if let owner = chat.owner, !owner.isEmpty { owners[chat.key] = owner }
            refreshGeneration(for: chat.key)
            order.append(chat.key)
        }
        for tombstone in file.tombstones ?? [] {
            tombstones[TombstoneID(key: tombstone.key, chatID: tombstone.chatID)] = tombstone
        }
        roomTexts = file.roomTexts.filter { !$0.value.isEmpty }
        roomFiles = file.roomFiles
            .mapValues { $0.compactMap(Self.stagedFileStillThere) }
            .filter { !$0.value.isEmpty }
    }

    /// The staged files the drafts hold, by name: the launch's sweep of old
    /// staged files leaves them.
    var stagedFileNames: Set<String> {
        let attachments = drafts.values.flatMap(\.attachments) + roomFiles.values.flatMap { $0 }
        return Set(attachments.compactMap { attachment in
            URL(string: attachment.uri).flatMap { $0.isFileURL ? $0.lastPathComponent : nil }
        })
    }

    /// A kept draft's file as it is now: its staged copy where it was
    /// written, or by the same name in the staging folder when an update
    /// moved the app's folders. Nil when iOS cleared it meanwhile. A file
    /// that isn't on the phone stays as it is.
    static func stagedFileStillThere(_ attachment: Attachment) -> Attachment? {
        guard let url = URL(string: attachment.uri), url.isFileURL else { return attachment }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: url.path) { return attachment }
        let moved = AttachmentStaging.directory.appendingPathComponent(url.lastPathComponent)
        guard fileManager.fileExists(atPath: moved.path) else { return nil }
        var found = attachment
        found.uri = moved.absoluteString
        return found
    }
}

/// What `ComposerDraftStore` keeps between runs, most recently used chat
/// draft last.
private struct ComposerDraftFile: Codable {
    struct Chat: Codable {
        let key: ComposerDraftKey
        let text: String
        let attachments: [Attachment]
        let replyAuthor: String?
        let replyText: String?
        let replyThreadID: String?
        /// Every quote, with its comment (desktop issue 1672); a draft kept
        /// before then has the one quote above.
        let replyQuotes: [ComposerQuote]?
        let owner: String?
        /// Last synced-content change, epoch ms; missing in older files is 0.
        let updatedAt: Double?

        init(key: ComposerDraftKey, draft: ComposerDraft, owner: String?, updatedAt: Double? = nil) {
            self.key = key
            text = draft.text
            attachments = draft.attachments
            replyAuthor = draft.replyReference?.authorName
            replyText = draft.replyReference?.text
            replyThreadID = draft.replyReference?.threadID
            replyQuotes = draft.replyReference?.quotes
            self.owner = owner
            self.updatedAt = updatedAt
        }

        var draft: ComposerDraft {
            let reply = replyQuotes.flatMap { ComposerReplyReference(quotes: $0, threadID: replyThreadID) }
                ?? replyAuthor.flatMap { author in
                    replyText.map { ComposerReplyReference(authorName: author, text: $0, threadID: replyThreadID) }
                }
            return ComposerDraft(text: text, attachments: attachments, replyReference: reply)
        }
    }

    var chats: [Chat]
    var roomTexts: [String: String]
    var roomFiles: [String: [Attachment]]
    /// Explicit clears/sends waiting to reach the host; absent in older
    /// files.
    var tombstones: [ComposerDraftTombstone]?

    var isEmpty: Bool {
        chats.isEmpty && roomTexts.isEmpty && roomFiles.isEmpty && (tombstones?.isEmpty ?? true)
    }
}
