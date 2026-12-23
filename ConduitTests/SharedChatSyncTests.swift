import Foundation
import XCTest
@testable import Conduit

/// Composer drafts and starred chats shared through the notifier's
/// chat-sync route: timestamps, tombstones, wire mapping and applying the
/// host's newer copy.
@MainActor
final class SharedChatSyncTests: XCTestCase {
    private func makeChat(_ id: String = "chat-1", lineageRootId: String? = nil) -> SessionSummary {
        SessionSummary(
            id: id,
            alternateIds: [],
            title: "Chat",
            model: "Hermes",
            updatedLabel: "now",
            profile: "default",
            source: .chat,
            isActive: false,
            isArchived: false,
            lineageRootId: lineageRootId
        )
    }

    private func makeKey(_ dashboard: UUID, _ id: String = "chat-1", profile: String = "default") -> ComposerDraftKey {
        ComposerDraftKey(dashboard: dashboard, profile: profile, sessionID: id)
    }

    private func makeDefaults() -> UserDefaults {
        let name = "SharedChatSyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func draftsFile() -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedChatSyncTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("drafts.json")
    }

    // MARK: - Stars

    func testStarsLegacyStorageMigratesWithZeroTimestamp() throws {
        let defaults = makeDefaults()
        let legacy = ["default": ["chat-1"]]
        defaults.set(try JSONEncoder().encode(legacy), forKey: SessionStars.storageKey)

        let stars = SessionStars(defaults: defaults)
        XCTAssertEqual(stars.idsByProfile["default"], ["chat-1"])
        XCTAssertEqual(
            stars.sharedChatStarRecords(for: "default")["chat-1"],
            SharedChatSync.StarRecord(starred: true, updatedAt: 0)
        )
    }

    func testStarsSetRecordsTimestampsAndUnstarKeepsTombstone() {
        let chat = makeChat()
        var stars = SessionStars()

        stars.set(chat, starred: true, profile: "default", now: 100)
        XCTAssertTrue(stars.isStarred(chat, profile: "default"))
        XCTAssertEqual(
            stars.sharedChatStarRecords(for: "default")["chat-1"],
            SharedChatSync.StarRecord(starred: true, updatedAt: 100)
        )

        stars.set(chat, starred: false, profile: "default", now: 200)
        XCTAssertFalse(stars.isStarred(chat, profile: "default"))
        XCTAssertTrue(stars.idsByProfile.isEmpty)
        let tombstone = stars.sharedChatStarRecords(for: "default")["chat-1"]
        XCTAssertEqual(tombstone?.starred, false)
        XCTAssertEqual(tombstone?.updatedAt, 200)
    }

    func testStarsApplyHostRecordsNewerWinsAndTombstoneIsNotReuploaded() {
        let chat = makeChat()
        var stars = SessionStars()
        stars.set(chat, starred: true, profile: "default", now: 100)

        // An older host star doesn't undo a newer local unstar.
        stars.set(chat, starred: false, profile: "default", now: 200)
        stars.applySharedChatStarRecords(
            ["chat-1": SharedChatSync.StarRecord(starred: true, updatedAt: 150)],
            profile: "default"
        )
        XCTAssertFalse(stars.isStarred(chat, profile: "default"))
        XCTAssertEqual(stars.sharedChatStarRecords(for: "default")["chat-1"]?.updatedAt, 200)

        // A newer host star adds the id.
        stars.applySharedChatStarRecords(
            ["chat-1": SharedChatSync.StarRecord(starred: true, updatedAt: 300)],
            profile: "default"
        )
        XCTAssertTrue(stars.isStarred(chat, profile: "default"))

        // A newer host unstar removes the id and keeps its timestamped record.
        stars.applySharedChatStarRecords(
            ["chat-1": SharedChatSync.StarRecord(starred: false, updatedAt: 400)],
            profile: "default"
        )
        XCTAssertFalse(stars.isStarred(chat, profile: "default"))
        XCTAssertEqual(stars.sharedChatStarRecords(for: "default")["chat-1"]?.starred, false)
        XCTAssertEqual(stars.sharedChatStarRecords(for: "default")["chat-1"]?.updatedAt, 400)
    }

    func testStarsTombstonePersistsWhenItIsTheOnlyRecord() {
        let defaults = makeDefaults()
        let chat = makeChat()
        var stars = SessionStars()
        stars.set(chat, starred: true, profile: "default", now: 100)
        stars.set(chat, starred: false, profile: "default", now: 200)
        stars.save(to: defaults, scope: "scope")

        // The old main key stays absent when there are no visible stars.
        XCTAssertNil(defaults.data(forKey: SessionStars.storageKey(scope: "scope")))
        let loaded = SessionStars(defaults: defaults, scope: "scope")
        XCTAssertEqual(loaded.sharedChatStarRecords(for: "default")["chat-1"]?.starred, false)
        XCTAssertEqual(loaded.sharedChatStarRecords(for: "default")["chat-1"]?.updatedAt, 200)
    }

    func testStarsPruneTombstoneOnceHostHoldsIt() {
        let chat = makeChat()
        var stars = SessionStars()
        stars.set(chat, starred: true, profile: "default", now: 100)
        stars.set(chat, starred: false, profile: "default", now: 200)

        stars.pruneSharedChatStarTombstones(
            hostRecords: ["chat-1": SharedChatSync.StarRecord(starred: false, updatedAt: 200)],
            profile: "default"
        )
        XCTAssertNil(stars.sharedChatStarRecords(for: "default")["chat-1"])
    }

    // MARK: - Composer drafts

    func testDraftSaveTimestampsOnlyWhenSyncedContentChanges() {
        let dashboard = UUID()
        var clock = 1000.0
        let store = ComposerDraftStore(capacity: 12, now: { clock })
        let key = makeKey(dashboard)
        let attachment = Attachment(
            id: "a1", name: "plan.txt", uri: "file:///tmp/plan.txt",
            mimeType: "text/plain", kind: .document
        )

        store.save(ComposerDraft(text: "Hello", attachments: []), for: key)
        var records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-1"]?.text, "Hello")
        XCTAssertEqual(records["chat-1"]?.updatedAt, 1000)

        clock = 2000
        store.save(ComposerDraft(text: "Hello", attachments: []), for: key)
        records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-1"]?.updatedAt, 1000, "unchanged content keeps its timestamp")

        clock = 2500
        store.save(ComposerDraft(text: "Hello", attachments: [attachment]), for: key)
        records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-1"]?.updatedAt, 1000, "attachments stay device-local")

        clock = 3000
        let reply = ComposerReplyReference(quotes: [
            ComposerQuote(authorName: "Furina", text: "Earlier", comment: "note"),
        ])!
        store.save(ComposerDraft(text: "Hello", attachments: [], replyReference: reply), for: key)
        records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-1"]?.updatedAt, 3000)
        XCTAssertEqual(records["chat-1"]?.quotes?.first?.author, "Furina")
        XCTAssertEqual(records["chat-1"]?.quotes?.first?.comment, "note")
    }

    func testDraftExportExcludesNewConversationDashboardlessAndAttachmentOnly() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 100 })
        let newKey = makeKey(dashboard, ComposerDraftKey.newConversationSessionID)
        let nilDashboard = ComposerDraftKey(dashboard: nil, profile: "default", sessionID: "chat-nil")
        let otherProfile = makeKey(dashboard, "chat-other", profile: "work")
        let attachmentOnly = makeKey(dashboard, "chat-attachment")
        let attachment = Attachment(
            id: "a1", name: "plan.txt", uri: "file:///tmp/plan.txt",
            mimeType: "text/plain", kind: .document
        )

        store.save(ComposerDraft(text: "new", attachments: []), for: newKey)
        store.save(ComposerDraft(text: "nil", attachments: []), for: nilDashboard)
        store.save(ComposerDraft(text: "other", attachments: []), for: otherProfile)
        store.save(ComposerDraft(text: "", attachments: [attachment]), for: attachmentOnly)

        XCTAssertTrue(store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default").isEmpty)
        XCTAssertEqual(
            Set(store.sharedChatDraftRecords(dashboardID: dashboard, profile: "work").keys),
            ["chat-other"]
        )
    }

    func testDraftExplicitRemovalsRecordTombstonesButInternalRemovalsDoNot() {
        let dashboard = UUID()
        var clock = 100.0
        let store = ComposerDraftStore(capacity: 12, now: { clock })
        let first = makeKey(dashboard, "chat-1")

        store.save(ComposerDraft(text: "One", attachments: []), for: first)
        clock = 200
        store.removeDraft(for: first)
        var records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-1"]?.isCleared, true)
        XCTAssertEqual(records["chat-1"]?.updatedAt, 200)

        let second = makeKey(dashboard, "chat-2")
        store.save(ComposerDraft(text: "Two", attachments: []), for: second)
        let bucket = store.submissionBucket(for: second)
        clock = 300
        store.removeDraft(for: bucket)
        records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-2"]?.isCleared, true)
        XCTAssertEqual(records["chat-2"]?.updatedAt, 300)

        let newKey = makeKey(dashboard, ComposerDraftKey.newConversationSessionID)
        store.save(ComposerDraft(text: "New", attachments: []), for: newKey)
        clock = 350
        store.removeDraft(for: newKey)
        records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertNil(records[ComposerDraftKey.newConversationSessionID])

        let third = makeKey(dashboard, "chat-3")
        store.save(ComposerDraft(text: "Three", attachments: []), for: third)
        clock = 400
        store.save(.empty, for: third)
        records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-3"]?.isCleared, true)

        // Eviction (capacity), migration, return and whole-store clears
        // remove drafts without leaving tombstones.
        let evicting = ComposerDraftStore(capacity: 1, now: { 500 })
        evicting.save(ComposerDraft(text: "A", attachments: []), for: makeKey(dashboard, "chat-a"))
        evicting.save(ComposerDraft(text: "B", attachments: []), for: makeKey(dashboard, "chat-b"))
        let evictedRecords = evicting.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertNil(evictedRecords["chat-a"])
        XCTAssertEqual(evictedRecords["chat-b"]?.text, "B")

        let migrating = ComposerDraftStore(capacity: 12, now: { 600 })
        let runtimeKey = makeKey(dashboard, "runtime-id")
        let storedKey = makeKey(dashboard, "stored-id")
        migrating.save(ComposerDraft(text: "Moved", attachments: []), for: runtimeKey, owner: "stored-id")
        migrating.migrateDraft(from: runtimeKey, to: storedKey)
        let migratedRecords = migrating.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(migratedRecords["stored-id"]?.text, "Moved")
        XCTAssertNil(migratedRecords["runtime-id"])

        let returning = ComposerDraftStore(capacity: 12, now: { 650 })
        let source = makeKey(dashboard, "runtime-alias")
        returning.save(ComposerDraft(text: "Return", attachments: []), for: source)
        returning.returnDraft(from: source, toOwner: "durable-chat")
        let returnedRecords = returning.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(returnedRecords["durable-chat"]?.text, "Return")
        XCTAssertNil(returnedRecords["runtime-alias"])

        let otherDashboard = UUID()
        let clearing = ComposerDraftStore(capacity: 12, now: { 700 })
        clearing.save(ComposerDraft(text: "Keep", attachments: []), for: makeKey(dashboard, "keep"))
        clearing.save(ComposerDraft(text: "Gone", attachments: []), for: makeKey(otherDashboard, "gone"))
        clearing.removeDrafts(forDashboard: otherDashboard)
        XCTAssertTrue(clearing.sharedChatDraftRecords(dashboardID: otherDashboard, profile: "default").isEmpty)
        XCTAssertEqual(
            clearing.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["keep"]?.text,
            "Keep"
        )
        clearing.removeAll()
        XCTAssertTrue(clearing.sharedChatDraftRecords(dashboardID: dashboard, profile: "default").isEmpty)
    }

    func testDraftApplyHostCopyKeepsAttachmentsMapsQuotesAndDropsOldLocalFields() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 100 })
        let key = makeKey(dashboard)
        let attachment = Attachment(
            id: "a1", name: "plan.txt", uri: "file:///tmp/plan.txt",
            mimeType: "text/plain", kind: .document
        )
        store.save(ComposerDraft(text: "Local", attachments: [attachment]), for: key)

        let quote = SharedChatSync.QuoteRecord(author: "Furina", text: "Earlier", comment: "note")
        let remote = SharedChatSync.DraftRecord(text: "From host", quotes: [quote], updatedAt: 500)
        store.applySharedChatDraftRecords(
            ["chat-1": remote], dashboardID: dashboard, profile: "default"
        )

        let draft = store.draft(for: key)
        XCTAssertEqual(draft.text, "From host")
        XCTAssertEqual(draft.attachments, [attachment])
        let reference = draft.replyReference
        XCTAssertNil(reference?.threadID)
        XCTAssertEqual(reference?.quotes.first?.authorName, "Furina")
        XCTAssertEqual(reference?.quotes.first?.text, "Earlier")
        XCTAssertEqual(reference?.quotes.first?.comment, "note")
        XCTAssertNil(reference?.quotes.first?.messageID)
        XCTAssertEqual(reference?.quotes.first?.isPassage, false)
        XCTAssertNil(reference?.quotes.first?.occurrence)
        XCTAssertEqual(
            store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["chat-1"]?.updatedAt,
            500
        )

        // An older host copy doesn't overwrite a newer local edit.
        store.applySharedChatDraftRecords(
            ["chat-1": SharedChatSync.DraftRecord(text: "Old", updatedAt: 400)],
            dashboardID: dashboard, profile: "default"
        )
        XCTAssertEqual(store.draft(for: key).text, "From host")

        // A newer cleared record drops the synced words and quotes but keeps
        // this device's staged file as an attachment-only draft.
        store.applySharedChatDraftRecords(
            ["chat-1": SharedChatSync.DraftRecord(updatedAt: 600, cleared: true)],
            dashboardID: dashboard, profile: "default"
        )
        XCTAssertTrue(store.hasDraft(for: key))
        XCTAssertEqual(store.draft(for: key).text, "")
        XCTAssertEqual(store.draft(for: key).attachments, [attachment])
        XCTAssertEqual(store.updatedAtOf(key), 600)
        XCTAssertNil(store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["chat-1"])
    }

    func testDraftApplyCreatesOwnedDraftAndRespectsCapacity() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 1, now: { 100 })
        let second = SharedChatSync.DraftRecord(text: "Second", updatedAt: 200)
        let third = SharedChatSync.DraftRecord(text: "Third", updatedAt: 300)
        store.applySharedChatDraftRecords(
            ["chat-2": second, "chat-3": third],
            dashboardID: dashboard, profile: "default"
        )

        let secondKey = makeKey(dashboard, "chat-2")
        let thirdKey = makeKey(dashboard, "chat-3")
        XCTAssertFalse(store.hasDraft(for: secondKey), "oldest remote draft makes room for the newest")
        XCTAssertTrue(store.hasDraft(for: thirdKey))
        XCTAssertEqual(store.owner(of: thirdKey), "chat-3")
        XCTAssertEqual(store.draft(for: thirdKey).text, "Third")
        let records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertNil(records["chat-2"])
        XCTAssertEqual(records["chat-3"]?.text, "Third")
    }

    func testDraftPruneTombstoneOnceHostHoldsIt() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 100 })
        let key = makeKey(dashboard)
        store.save(ComposerDraft(text: "Draft", attachments: []), for: key)
        store.removeDraft(for: key)
        XCTAssertEqual(
            store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["chat-1"]?.isCleared,
            true
        )

        store.pruneSharedChatDraftTombstones(
            hostRecords: ["chat-1": SharedChatSync.DraftRecord(updatedAt: 100, cleared: true)],
            dashboardID: dashboard, profile: "default"
        )
        XCTAssertTrue(store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default").isEmpty)
    }

    // MARK: - Kept drafts

    func testDraftTimestampsAndTombstonesRoundTripThroughFile() {
        let file = draftsFile()
        let dashboard = UUID()
        var clock = 500.0
        let first = ComposerDraftStore(fileURL: file, now: { clock })
        let saved = makeKey(dashboard, "chat-1")
        let cleared = makeKey(dashboard, "chat-2")
        first.save(ComposerDraft(text: "Saved", attachments: []), for: saved)
        clock = 600
        first.save(ComposerDraft(text: "Cleared", attachments: []), for: cleared)
        clock = 700
        first.removeDraft(for: cleared)
        first.flush()

        let next = ComposerDraftStore(fileURL: file)
        let records = next.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-1"]?.text, "Saved")
        XCTAssertEqual(records["chat-1"]?.updatedAt, 500)
        XCTAssertEqual(records["chat-2"]?.isCleared, true)
        XCTAssertEqual(records["chat-2"]?.updatedAt, 700)
    }

    func testDraftFileWithoutTimestampOrTombstonesStillLoads() throws {
        let file = draftsFile()
        let dashboard = UUID()
        let json: [String: Any] = [
            "chats": [[
                "key": [
                    "dashboard": dashboard.uuidString,
                    "profile": "default",
                    "sessionID": "chat-1",
                ],
                "text": "Legacy draft",
                "attachments": [Any](),
            ]],
            "roomTexts": [String: Any](),
            "roomFiles": [String: Any](),
        ]
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try JSONSerialization.data(withJSONObject: json).write(to: file)

        let store = ComposerDraftStore(fileURL: file)
        let records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-1"]?.text, "Legacy draft")
        XCTAssertEqual(records["chat-1"]?.updatedAt, 0)
    }

    // MARK: - Wire format and merge

    func testSharedChatSyncDecodesSnapshotAndEncodesUploadBody() {
        let response: [String: Any] = [
            "ok": true,
            "revision": 7,
            "server_time": 123.5,
            "drafts": [
                "chat-1": [
                    "text": "Hi",
                    "quotes": [["author": "Furina", "text": "Earlier", "comment": "note"]],
                    "updated_at": 1000,
                    "by": "Phone",
                ],
            ],
            "stars": [
                "chat-1": ["starred": true, "updated_at": 2000, "by": "Phone"],
                "chat-2": ["starred": false, "updated_at": 3000],
            ],
        ]
        let snapshot = SharedChatSync.snapshot(from: response)
        XCTAssertEqual(snapshot?.revision, 7)
        XCTAssertEqual(snapshot?.serverTime, 123.5)
        XCTAssertEqual(snapshot?.drafts["chat-1"]?.text, "Hi")
        XCTAssertEqual(snapshot?.drafts["chat-1"]?.quotes?.first?.comment, "note")
        XCTAssertEqual(snapshot?.drafts["chat-1"]?.by, "Phone")
        XCTAssertEqual(snapshot?.stars["chat-1"]?.starred, true)
        XCTAssertEqual(snapshot?.stars["chat-2"]?.updatedAt, 3000)
        // A malformed answer isn't an empty host (which would clear nothing
        // here anyway, but must not be applied as a snapshot).
        XCTAssertNil(SharedChatSync.snapshot(from: ["ok": true]))
        XCTAssertNil(SharedChatSync.snapshot(from: ["ok": true, "drafts": [String: Any]()]))

        let draft = SharedChatSync.DraftRecord(
            text: "Hi",
            quotes: [SharedChatSync.QuoteRecord(author: "Furina", text: "Earlier", comment: "note")],
            updatedAt: 1000
        )
        let star = SharedChatSync.StarRecord(starred: true, updatedAt: 2000)
        let cleared = SharedChatSync.DraftRecord(updatedAt: 1500, cleared: true)
        let body = SharedChatSync.requestBody(
            installationID: "install", device: "Conduit",
            drafts: ["chat-1": draft, "chat-3": cleared], stars: ["chat-1": star]
        )
        XCTAssertEqual(body["installation_id"] as? String, "install")
        XCTAssertEqual(body["device"] as? String, "Conduit")
        let rawDrafts = body["drafts"] as? [String: Any]
        let rawDraft = rawDrafts?["chat-1"] as? [String: Any]
        XCTAssertEqual(rawDraft?["text"] as? String, "Hi")
        XCTAssertEqual(rawDraft?["updated_at"] as? Double, 1000)
        XCTAssertNil(rawDraft?["by"])
        let rawQuotes = rawDraft?["quotes"] as? [[String: Any]]
        XCTAssertEqual(rawQuotes?.first?["author"] as? String, "Furina")
        XCTAssertEqual(rawQuotes?.first?["comment"] as? String, "note")
        let rawCleared = rawDrafts?["chat-3"] as? [String: Any]
        XCTAssertEqual(rawCleared?["cleared"] as? Bool, true)
        XCTAssertNil(rawCleared?["text"])
        XCTAssertNil(rawCleared?["quotes"])
        let rawStars = body["stars"] as? [String: Any]
        let rawStar = rawStars?["chat-1"] as? [String: Any]
        XCTAssertEqual(rawStar?["starred"] as? Bool, true)
        XCTAssertEqual(rawStar?["updated_at"] as? Double, 2000)
    }

    func testSharedChatSyncUploadsNewerOrMissingRecordsIncludingTombstones() {
        let localDrafts = [
            "new": SharedChatSync.DraftRecord(text: "new", updatedAt: 100),
            "newer": SharedChatSync.DraftRecord(text: "newer", updatedAt: 200),
            "older": SharedChatSync.DraftRecord(text: "older", updatedAt: 50),
            "equal": SharedChatSync.DraftRecord(text: "draft", updatedAt: 100),
            "tieClear": SharedChatSync.DraftRecord(updatedAt: 100, cleared: true),
        ]
        let hostDrafts = [
            "newer": SharedChatSync.DraftRecord(text: "host", updatedAt: 150),
            "older": SharedChatSync.DraftRecord(text: "host", updatedAt: 100),
            "equal": SharedChatSync.DraftRecord(text: "host", updatedAt: 100),
            "tieClear": SharedChatSync.DraftRecord(text: "host", updatedAt: 100),
        ]
        let localStars = [
            "newStar": SharedChatSync.StarRecord(starred: true, updatedAt: 100),
            "newerStar": SharedChatSync.StarRecord(starred: true, updatedAt: 200),
            "olderStar": SharedChatSync.StarRecord(starred: true, updatedAt: 50),
            "equalStar": SharedChatSync.StarRecord(starred: true, updatedAt: 100),
            "tieUnstar": SharedChatSync.StarRecord(starred: false, updatedAt: 100),
        ]
        let hostStars = [
            "newerStar": SharedChatSync.StarRecord(starred: false, updatedAt: 150),
            "olderStar": SharedChatSync.StarRecord(starred: true, updatedAt: 100),
            "equalStar": SharedChatSync.StarRecord(starred: true, updatedAt: 100),
            "tieUnstar": SharedChatSync.StarRecord(starred: true, updatedAt: 100),
        ]

        let upload = SharedChatSync.uploads(
            localDrafts: localDrafts, hostDrafts: hostDrafts,
            localStars: localStars, hostStars: hostStars
        )
        // Equal timestamps stand on the host's copy rather than re-uploading.
        XCTAssertEqual(Set(upload.drafts.keys), ["new", "newer"])
        XCTAssertEqual(Set(upload.stars.keys), ["newStar", "newerStar"])
        XCTAssertEqual(upload.drafts["newer"]?.text, "newer")
        XCTAssertEqual(upload.stars["newStar"]?.starred, true)
    }


    // MARK: - Findings from review

    func testDraftRemovingWordsButKeepingAttachmentRecordsClearAndKeepsAttachment() {
        let dashboard = UUID()
        var clock = 1000.0
        let store = ComposerDraftStore(capacity: 12, now: { clock })
        let key = makeKey(dashboard)
        let attachment = Attachment(
            id: "a1", name: "plan.txt", uri: "file:///tmp/plan.txt",
            mimeType: "text/plain", kind: .document
        )
        store.save(ComposerDraft(text: "Hello", attachments: []), for: key)
        clock = 2000
        store.save(ComposerDraft(text: "", attachments: [attachment]), for: key)
        let records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-1"]?.cleared, true)
        XCTAssertEqual(records["chat-1"]?.updatedAt, 2000)
        XCTAssertEqual(store.draft(for: key).attachments, [attachment])

        // The host's echo of that clear keeps the attachment-only draft here.
        store.applySharedChatDraftRecords(
            ["chat-1": SharedChatSync.DraftRecord(updatedAt: 2000, cleared: true)],
            dashboardID: dashboard, profile: "default"
        )
        XCTAssertEqual(store.draft(for: key).attachments, [attachment])
        XCTAssertEqual(store.draft(for: key).text, "")

        // Adding a file after a clear doesn't take the clear back; new words do.
        let another = makeKey(dashboard, "chat-2")
        clock = 3000
        store.save(ComposerDraft(text: "old", attachments: []), for: another)
        clock = 3500
        store.save(ComposerDraft(text: "", attachments: []), for: another)
        clock = 4000
        store.save(ComposerDraft(text: "", attachments: [attachment]), for: another)
        XCTAssertEqual(
            store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["chat-2"]?.cleared,
            true
        )
        clock = 5000
        store.save(ComposerDraft(text: "new", attachments: [attachment]), for: another)
        let afterWords = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["chat-2"]
        XCTAssertEqual(afterWords?.isCleared, false)
        XCTAssertEqual(afterWords?.text, "new")
        XCTAssertEqual(afterWords?.updatedAt, 5000)
    }

    func testDraftIdenticalHostCopyKeepsSubmissionGenerationAndSuccessfulSendRemovesIt() {
        let dashboard = UUID()
        var clock = 1000.0
        let store = ComposerDraftStore(capacity: 12, now: { clock })
        let key = makeKey(dashboard)
        store.save(ComposerDraft(text: "Hi", attachments: []), for: key)
        let bucket = store.submissionBucket(for: key)
        XCTAssertNotNil(bucket.generation)

        store.applySharedChatDraftRecords(
            ["chat-1": SharedChatSync.DraftRecord(text: "Hi", quotes: [], updatedAt: 1000)],
            dashboardID: dashboard, profile: "default"
        )
        XCTAssertEqual(store.submissionBucket(for: key), bucket)

        store.removeDraft(for: bucket)
        XCTAssertFalse(store.hasDraft(for: key))
        let records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["chat-1"]?.cleared, true)
    }

    func testDraftFreshSendBeforeAnySaveStillRecordsClearButKeepsNewerSavedWords() {
        let dashboard = UUID()
        var clock = 1000.0
        let store = ComposerDraftStore(capacity: 12, now: { clock })
        let fresh = makeKey(dashboard, "fresh")
        let bucket = store.submissionBucket(for: fresh)
        XCTAssertNil(bucket.generation)
        store.removeDraft(for: bucket)
        XCTAssertEqual(
            store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["fresh"]?.cleared,
            true
        )

        let typing = makeKey(dashboard, "typing")
        let typingBucket = store.submissionBucket(for: typing)
        XCTAssertNil(typingBucket.generation)
        clock = 2000
        store.save(ComposerDraft(text: "newer words", attachments: []), for: typing)
        store.removeDraft(for: typingBucket)
        XCTAssertTrue(store.hasDraft(for: typing))
        let record = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["typing"]
        XCTAssertEqual(record?.text, "newer words")
        XCTAssertEqual(record?.isCleared, false)
    }

    func testDashboardCleanupDropsItsDraftTombstonesToo() {
        let dashboard = UUID()
        var clock = 1000.0
        let store = ComposerDraftStore(capacity: 12, now: { clock })
        let key = makeKey(dashboard)
        store.save(ComposerDraft(text: "words", attachments: []), for: key)
        clock = 2000
        store.save(ComposerDraft(text: "", attachments: []), for: key)
        XCTAssertEqual(
            store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["chat-1"]?.cleared,
            true
        )
        store.removeDrafts(forDashboard: dashboard)
        XCTAssertNil(store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["chat-1"])
    }


    func testDraftEchoOfQuotedPassageKeepsLocalMarkersAndSubmissionGeneration() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 1000 })
        let key = makeKey(dashboard)
        let quote = ComposerQuote(
            authorName: "Furina", text: "quoted words", comment: "why",
            messageID: "message-1", isPassage: true, occurrence: nil
        )
        let reference = ComposerReplyReference(quotes: [quote], threadID: nil)
        store.save(ComposerDraft(text: "reply", attachments: [], replyReference: reference), for: key)
        let bucket = store.submissionBucket(for: key)
        XCTAssertNotNil(bucket.generation)

        store.applySharedChatDraftRecords(
            ["chat-1": SharedChatSync.DraftRecord(
                text: "reply",
                quotes: [SharedChatSync.QuoteRecord(author: "Furina", text: "quoted words", comment: "why")],
                updatedAt: 1000
            )],
            dashboardID: dashboard, profile: "default"
        )
        XCTAssertEqual(store.submissionBucket(for: key), bucket)
        XCTAssertEqual(store.draft(for: key).replyReference?.quotes.first?.isPassage, true)
        XCTAssertEqual(store.draft(for: key).replyReference?.quotes.first?.messageID, "message-1")

        store.removeDraft(for: bucket)
        XCTAssertFalse(store.hasDraft(for: key))
    }

    func testReturnDraftToOwnerKeepsItsOldTimestamp() {
        let dashboard = UUID()
        var clock = 1000.0
        let store = ComposerDraftStore(capacity: 12, now: { clock })
        let source = makeKey(dashboard, "runtime-id")
        store.save(ComposerDraft(text: "old words", attachments: []), for: source, owner: "runtime-id")
        clock = 2000
        store.returnDraft(from: source, toOwner: "durable-owner")
        let destination = makeKey(dashboard, "durable-owner")
        XCTAssertEqual(store.draft(for: destination).text, "old words")
        XCTAssertEqual(store.updatedAtOf(destination), 1000)
        XCTAssertEqual(store.owner(of: destination), "durable-owner")
    }

    func testDraftUpdateAttachmentsKeepsHostWordsStampAndOwner() {
        let dashboard = UUID()
        var clock = 100.0
        let store = ComposerDraftStore(capacity: 12, now: { clock })
        let key = makeKey(dashboard)
        let first = Attachment(id: "a1", name: "one.txt", uri: "file:///tmp/one.txt", mimeType: "text/plain", kind: .document)
        let second = Attachment(id: "a2", name: "two.txt", uri: "file:///tmp/two.txt", mimeType: "text/plain", kind: .document)
        store.save(ComposerDraft(text: "host words", attachments: [first]), for: key, owner: "durable")
        store.applySharedChatDraftRecords(
            ["durable": SharedChatSync.DraftRecord(text: "newer host words", updatedAt: 500)],
            dashboardID: dashboard, profile: "default"
        )
        clock = 900
        store.updateAttachments([first, second], for: key)
        XCTAssertEqual(store.draft(for: key).text, "newer host words")
        XCTAssertEqual(store.draft(for: key).attachments, [first, second])
        XCTAssertEqual(store.updatedAtOf(key), 500)
        XCTAssertEqual(store.owner(of: key), "durable")

        let filesOnly = makeKey(dashboard, "files-only")
        store.save(ComposerDraft(text: "", attachments: [first]), for: filesOnly)
        store.updateAttachments([], for: filesOnly)
        XCTAssertFalse(store.hasDraft(for: filesOnly))
    }

    func testHostImportEvictionKeepsDraftsTheHostCannotRestore() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 2, now: { 100 })
        let filesOnly = makeKey(dashboard, "files-only")
        let localOnly = makeKey(dashboard, "local-only")
        let hostDraft = makeKey(dashboard, "host-chat")
        let attachment = Attachment(id: "a1", name: "plan.txt", uri: "file:///tmp/plan.txt", mimeType: "text/plain", kind: .document)
        store.save(ComposerDraft(text: "", attachments: [attachment]), for: filesOnly)
        store.save(ComposerDraft(text: "not uploaded yet", attachments: []), for: localOnly)
        store.applySharedChatDraftRecords(
            ["host-chat": SharedChatSync.DraftRecord(text: "from host", updatedAt: 500)],
            dashboardID: dashboard, profile: "default"
        )
        XCTAssertTrue(store.hasDraft(for: filesOnly))
        XCTAssertTrue(store.hasDraft(for: localOnly))
        XCTAssertFalse(store.hasDraft(for: hostDraft))
    }

    func testHostRecordDoesNotOverwriteSlotOwnedByAnotherChat() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 100 })
        let key = makeKey(dashboard, "chat-1")
        let attachment = Attachment(id: "a1", name: "plan.txt", uri: "file:///tmp/plan.txt", mimeType: "text/plain", kind: .document)
        store.save(ComposerDraft(text: "my chat words", attachments: [attachment]), for: key, owner: "durable")
        store.applySharedChatDraftRecords(
            ["chat-1": SharedChatSync.DraftRecord(text: "other chat words", updatedAt: 500)],
            dashboardID: dashboard, profile: "default"
        )
        XCTAssertEqual(store.draft(for: key).text, "my chat words")
        XCTAssertEqual(store.draft(for: key).attachments, [attachment])
        XCTAssertEqual(store.updatedAtOf(key), 100)
        XCTAssertEqual(store.owner(of: key), "durable")
    }

    func testSavingUnderAReusedKeyKeepsAnotherChatsTombstoneUntilItsOwnWordsSave() throws {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 100 })
        let key = makeKey(dashboard, "chat-1")
        store.save(ComposerDraft(text: "old", attachments: []), for: key, owner: "durable-a")
        store.removeDraft(for: key, chatID: "durable-a")
        store.save(ComposerDraft(text: "successor words", attachments: []), for: key, owner: "durable-b")
        var records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["durable-a"]?.isCleared, true)
        XCTAssertEqual(records["durable-b"]?.text, "successor words")
        // The original chat's own save is what takes its clear back.
        store.save(ComposerDraft(text: "back in chat a", attachments: []), for: key, owner: "durable-a")
        records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        let restored = try XCTUnwrap(records["durable-a"])
        XCTAssertNil(restored.cleared)
        XCTAssertFalse(restored.isCleared)
        XCTAssertEqual(restored.text, "back in chat a")
    }

    func testClearsForTwoChatsUnderOneReusedKeyBothSurviveAndRoundTrip() throws {
        let dashboard = UUID()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("draft-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("drafts.json")
        let key = makeKey(dashboard, "chat-1")
        let store = ComposerDraftStore(capacity: 12, fileURL: file, now: { 100 })
        store.removeDraft(for: key, chatID: "durable-a")
        store.removeDraft(for: key, chatID: "durable-b")
        var records = store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["durable-a"]?.isCleared, true)
        XCTAssertEqual(records["durable-b"]?.isCleared, true)
        store.flush()
        let restored = ComposerDraftStore(capacity: 12, fileURL: file, now: { 200 })
        records = restored.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")
        XCTAssertEqual(records["durable-a"]?.isCleared, true)
        XCTAssertEqual(records["durable-b"]?.isCleared, true)
    }

    func testSendClearPredicateMatchesSentOrLoadedWordsOnly() {
        let loaded = ComposerDraft(text: "hi", attachments: [])
        let sent = ComposerDraft(text: "hi there", attachments: [])
        let newerHost = ComposerDraft(text: "newer host words", attachments: [])
        XCTAssertTrue(ComposerBar.clearsSubmittedDraft(stored: loaded, submitted: sent, baseline: loaded))
        XCTAssertTrue(ComposerBar.clearsSubmittedDraft(stored: sent, submitted: sent, baseline: loaded))
        XCTAssertFalse(ComposerBar.clearsSubmittedDraft(stored: newerHost, submitted: sent, baseline: loaded))
        XCTAssertFalse(ComposerBar.clearsSubmittedDraft(stored: sent, submitted: loaded, baseline: nil))
    }

    func testNewerHostUnstarOfRootClearsOlderLocalAliasStar() {
        var stars = SessionStars()
        let oldChat = makeChat("S")
        stars.set(oldChat, starred: true, profile: "default", now: 100)
        let aliases = ["S": "R"]
        let resolved = stars.resolvedStarAliases(aliases, profile: "default")
        XCTAssertEqual(resolved.sharedChatStarRecords(for: "default")["R"]?.starred, true)
        XCTAssertNil(resolved.sharedChatStarRecords(for: "default")["S"])
        stars = resolved
        stars.applySharedChatStarRecords(
            ["R": SharedChatSync.StarRecord(starred: false, updatedAt: 300)],
            profile: "default", aliases: aliases
        )
        let chat = makeChat("S", lineageRootId: "R")
        XCTAssertFalse(stars.isStarred(chat, profile: "default"))
        let records = stars.sharedChatStarRecords(for: "default")
        XCTAssertEqual(records["R"]?.starred, false)
        XCTAssertNil(records["S"])
    }

    // MARK: - Leftovers from #5046's reviews (issue #5067)

    func testStarAliasesCoverArchivedCronAndCatalogRowsForTheProfile() {
        let defaults = makeDefaults()
        let appState = AppState(defaults: defaults, loadSavedConnection: false)
        let live = makeChat("live")
        let archived = makeChat("old-archived", lineageRootId: "root-a")
        let cron = makeChat("cron-old", lineageRootId: "root-c")
        let catalogDefault = makeChat("catalog-old", lineageRootId: "root-d")
        var catalogOther = makeChat("other-profile-old", lineageRootId: "root-o")
        catalogOther.profile = "work"
        appState.sessions = [live]
        appState.cronSessions = [cron]
        appState.archivedSessions = [archived]
        appState.allProfilesCatalog = AllProfilesCatalog(
            dashboardID: appState.activeDashboardID,
            sessions: [catalogDefault, catalogOther],
            isLoaded: true
        )
        let rows = appState.sharedChatAliasRows()
        XCTAssertEqual(rows.count, 5)
        let aliases = AppState.sharedChatStarAliases(rows: rows, profile: "default")
        XCTAssertEqual(aliases["old-archived"], "root-a")
        XCTAssertEqual(aliases["cron-old"], "root-c")
        XCTAssertEqual(aliases["catalog-old"], "root-d")
        XCTAssertNil(aliases["other-profile-old"])
        XCTAssertNil(aliases["live"])
        // An archived chat's old-id star now reaches its root and the upload.
        var stars = SessionStars()
        let archivedChat = makeChat("old-archived", lineageRootId: "root-a")
        stars.set(archivedChat, starred: true, profile: "default", now: 100)
        let resolved = stars.resolvedStarAliases(aliases, profile: "default")
        XCTAssertEqual(resolved.sharedChatStarRecords(for: "default")["root-a"]?.starred, true)
        XCTAssertNil(resolved.sharedChatStarRecords(for: "default")["old-archived"])
    }

    func testPeekReadsADraftWithoutReorderingRecency() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 100 })
        let first = makeKey(dashboard, "a")
        let second = makeKey(dashboard, "b")
        store.save(ComposerDraft(text: "one", attachments: []), for: first)
        store.save(ComposerDraft(text: "two", attachments: []), for: second)
        XCTAssertEqual(store.keys, [second, first])
        XCTAssertEqual(store.peek(first).text, "one")
        XCTAssertEqual(store.keys, [second, first], "a peek must not count as a use")
        XCTAssertEqual(store.peek(makeKey(dashboard, "missing")), .empty)
        XCTAssertEqual(store.draft(for: first).text, "one")
        XCTAssertEqual(store.keys, [first, second])
    }

    func testSendClearWaitsForTheDraftItsDashboardStillKeeps() {
        let loaded = ComposerDraft(text: "hi", attachments: [])
        let sent = ComposerDraft(text: "hi there", attachments: [])
        XCTAssertTrue(ComposerBar.shouldClearSubmittedDraft(
            hasDraft: true, stored: loaded, submitted: sent, baseline: loaded,
            clearCountAtSend: 0, clearCountNow: 0))
        XCTAssertTrue(ComposerBar.shouldClearSubmittedDraft(
            hasDraft: false, stored: .empty, submitted: sent, baseline: loaded,
            clearCountAtSend: 0, clearCountNow: 0))
        XCTAssertFalse(ComposerBar.shouldClearSubmittedDraft(
            hasDraft: true, stored: loaded, submitted: sent, baseline: loaded,
            clearCountAtSend: 0, clearCountNow: 1))
        XCTAssertFalse(ComposerBar.shouldClearSubmittedDraft(
            hasDraft: true, stored: ComposerDraft(text: "newer host words", attachments: []),
            submitted: sent, baseline: loaded, clearCountAtSend: 3, clearCountNow: 3))

        // A fresh send with no dashboard clear during the await records the clear.
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 1000 })
        let key = makeKey(dashboard)
        store.save(sent, for: key)
        let bucket = store.submissionBucket(for: key)
        let countAtSend = store.clearCount(for: dashboard)
        XCTAssertTrue(ComposerBar.shouldClearSubmittedDraft(
            hasDraft: store.hasDraft(for: key), stored: store.peek(key), submitted: sent, baseline: loaded,
            clearCountAtSend: countAtSend, clearCountNow: store.clearCount(for: dashboard)))
        store.removeDraft(for: bucket)
        XCTAssertEqual(store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["chat-1"]?.cleared, true)

        // A dashboard clear during the await (a sign-out) keeps the guard off: no clear recorded.
        let signedOut = UUID()
        let kept = makeKey(signedOut, "chat-2")
        store.save(sent, for: kept)
        let keptBucket = store.submissionBucket(for: kept)
        let keptCountAtSend = store.clearCount(for: signedOut)
        store.removeDrafts(forDashboard: signedOut)
        XCTAssertFalse(ComposerBar.shouldClearSubmittedDraft(
            hasDraft: store.hasDraft(for: kept), stored: store.peek(kept), submitted: sent, baseline: loaded,
            clearCountAtSend: keptCountAtSend, clearCountNow: store.clearCount(for: signedOut)))
        store.removeDraft(for: keptBucket)
        XCTAssertNil(store.sharedChatDraftRecords(dashboardID: signedOut, profile: "default")["chat-2"])
    }

    func testAnEmptySaveWaitsOnlyForTheCollapsedSubmission() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 100 })
        let key = makeKey(dashboard, "chat-1")
        let words = ComposerDraft(text: "sent", attachments: [])
        var collapse = ComposerBar.CollapsedSubmission()
        func save(_ draft: ComposerDraft) {
            if !collapse.defersEmptySave(draft) { store.save(draft, for: key) }
        }
        save(words)
        let bucket = store.submissionBucket(for: key)
        let first = collapse.begin()
        save(.empty)
        XCTAssertEqual(store.peek(key), words)
        save(ComposerDraft(text: "typed after", attachments: []))
        XCTAssertEqual(store.peek(key).text, "typed after")
        save(words)
        XCTAssertEqual(store.peek(key), words)
        save(.empty)
        XCTAssertFalse(store.hasDraft(for: key))
        store.removeDraft(for: bucket)
        collapse.finish(first)
        XCTAssertEqual(store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["chat-1"]?.cleared, true)
    }

    func testRetypingIdenticalWordsDuringSendTakesANewGeneration() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 100 })
        let key = makeKey(dashboard)
        let words = ComposerDraft(text: "again", attachments: [])
        store.save(words, for: key)
        let original = store.submissionBucket(for: key)
        var collapse = ComposerBar.CollapsedSubmission()
        let id = collapse.begin()
        XCTAssertFalse(collapse.isRetyped(.empty))
        let retyped = collapse.isRetyped(words)
        XCTAssertFalse(collapse.defersEmptySave(words))
        if retyped { store.save(words, for: key) }
        // The generation is taken once: a file staged or taken back beside the same words isn't another edit.
        let staged = Attachment(id: "a1", name: "one.txt", uri: "file:///tmp/one.txt", mimeType: "text/plain", kind: .document)
        XCTAssertFalse(collapse.isRetyped(ComposerDraft(text: "again", attachments: [staged])))
        XCTAssertFalse(collapse.isRetyped(words))
        store.removeDraft(for: original)
        collapse.finish(id)
        XCTAssertEqual(store.peek(key), words)
        XCTAssertEqual(store.sharedChatDraftRecords(dashboardID: dashboard, profile: "default")["chat-1"]?.text, "again")
    }

    func testLoadingIdenticalWordsInAnotherChatEndsCollapseAndOlderCompletionCannotEndANewerOne() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 100 })
        let first = makeKey(dashboard, "a"), second = makeKey(dashboard, "b")
        let same = ComposerDraft(text: "same", attachments: [])
        store.save(same, for: first)
        store.save(same, for: second)
        var collapse = ComposerBar.CollapsedSubmission()
        let pending = collapse.begin()
        XCTAssertTrue(collapse.defersEmptySave(.empty))
        collapse.reset() // loadDraft for b
        if !collapse.defersEmptySave(.empty) { store.save(.empty, for: second) }
        XCTAssertFalse(store.hasDraft(for: second))
        XCTAssertEqual(store.peek(first), same)
        let next = collapse.begin()
        collapse.finish(pending)
        XCTAssertTrue(collapse.defersEmptySave(.empty))
        collapse.finish(next)
        XCTAssertFalse(collapse.defersEmptySave(.empty))
    }

    func testSameChatHandoffKeepsTimestampOwnerAndStagedFiles() {
        let dashboard = UUID()
        var clock = 1000.0
        let store = ComposerDraftStore(capacity: 12, now: { clock })
        let old = makeKey(dashboard, "runtime-id")
        let new = makeKey(dashboard, "durable-id")
        let first = Attachment(id: "a1", name: "one.txt", uri: "file:///tmp/one.txt", mimeType: "text/plain", kind: .document)
        let staged = Attachment(id: "a2", name: "two.txt", uri: "file:///tmp/two.txt", mimeType: "text/plain", kind: .document)
        store.save(ComposerDraft(text: "words", attachments: [first]), for: old, owner: "durable-id")
        let loaded = ComposerDraft(text: "words", attachments: [first])
        let field = ComposerDraft(text: "words", attachments: [first, staged])
        clock = 2000
        let handoff = ComposerBar.handOffSameChatDraft(
            store: store, loadedKey: old, destinationKey: new, owner: "durable-id",
            field: field, loaded: loaded
        )
        XCTAssertEqual(handoff, .kept(field))
        XCTAssertFalse(store.hasDraft(for: old))
        XCTAssertEqual(store.peek(new).text, "words")
        XCTAssertEqual(store.peek(new).attachments, [first, staged], "locally staged files move with the draft")
        XCTAssertEqual(store.updatedAtOf(new), 1000, "an unchanged handoff stamps no edit")
        XCTAssertEqual(store.owner(of: new), "durable-id")

        // An emptied field (it already took a remote clear) with nothing kept: nothing is put back.
        let cleared = makeKey(dashboard, "cleared-runtime")
        let clearedNext = makeKey(dashboard, "cleared-durable")
        XCTAssertEqual(ComposerBar.handOffSameChatDraft(
            store: store, loadedKey: cleared, destinationKey: clearedNext, owner: nil,
            field: .empty, loaded: .empty
        ), .staysCleared(.empty))
        XCTAssertFalse(store.hasDraft(for: clearedNext))

        // Words held only by the field (the store kept none, and the field is untouched): it saves them.
        let stagedWords = ComposerDraft(text: "only in the field", attachments: [])
        XCTAssertEqual(ComposerBar.handOffSameChatDraft(
            store: store, loadedKey: cleared, destinationKey: clearedNext, owner: nil,
            field: stagedWords, loaded: stagedWords
        ), .saveField)

        // Shared words edited since loading, or a field with no baseline: saved afresh.
        let edited = ComposerDraft(text: "edited here", attachments: [])
        XCTAssertEqual(ComposerBar.handOffSameChatDraft(
            store: store, loadedKey: old, destinationKey: new, owner: nil, field: edited, loaded: loaded
        ), .resaveAndDiscard)
        XCTAssertEqual(ComposerBar.handOffSameChatDraft(
            store: store, loadedKey: old, destinationKey: new, owner: nil, field: edited, loaded: nil
        ), .resaveAndDiscard)
    }

    func testALocalAttachmentChangeSchedulesNoSyncRound() {
        let dashboard = UUID()
        let store = ComposerDraftStore(capacity: 12, now: { 100 })
        var changes = 0
        store.onChange = { changes += 1 }
        let key = makeKey(dashboard, "chat-1")
        let file = Attachment(id: "a1", name: "one.txt", uri: "file:///tmp/one.txt", mimeType: "text/plain", kind: .document)
        store.save(ComposerDraft(text: "words", attachments: []), for: key)
        XCTAssertEqual(changes, 1)
        store.updateAttachments([file], for: key)
        XCTAssertEqual(changes, 1, "attachments stay on the device: nothing shared changed")
        store.updateAttachments([], for: key)
        XCTAssertEqual(changes, 1)
        let filesOnly = makeKey(dashboard, "files-only")
        store.save(ComposerDraft(text: "", attachments: [file]), for: filesOnly)
        let before = changes
        store.updateAttachments([], for: filesOnly)
        XCTAssertFalse(store.hasDraft(for: filesOnly))
        XCTAssertEqual(changes, before)
        // Words still change what's shared and do ask for a sync.
        store.save(ComposerDraft(text: "more", attachments: []), for: key)
        XCTAssertEqual(changes, before + 1)
    }
}
