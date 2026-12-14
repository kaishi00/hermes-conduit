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
    fileprivate let generation: UUID?
}

@MainActor
final class ComposerDraftStore {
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

    init(capacity: Int = 12, fileURL: URL? = nil) {
        self.capacity = max(0, capacity)
        self.fileURL = fileURL
        restoreFromFile()
    }

    func draft(for key: ComposerDraftKey) -> ComposerDraft {
        guard let draft = drafts[key] else { return .empty }
        touch(key)
        return draft
    }

    /// Saves `draft` under `key`. `owner`, the durable id of the chat it's
    /// for, replaces the one kept; nil keeps it (the same key's chat).
    func save(_ draft: ComposerDraft, for key: ComposerDraftKey, owner: String? = nil) {
        if draft.isEmpty {
            removeDraft(for: key)
            return
        }

        guard capacity > 0 else {
            removeDraft(for: key)
            return
        }

        drafts[key] = draft
        if let owner, !owner.isEmpty { owners[key] = owner }
        refreshGeneration(for: key)
        touch(key)
        evictIfNeeded(in: key.dashboard)
    }

    func hasDraft(for key: ComposerDraftKey) -> Bool {
        drafts[key] != nil
    }

    /// The durable id of the chat the draft under `key` was saved for, nil
    /// when the list named none then.
    func owner(of key: ComposerDraftKey) -> String? {
        drafts[key] == nil ? nil : owners[key]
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
        removeDraft(for: source)
        save(draft, for: destination, owner: owner)
    }

    /// A draft whose key's runtime id now names another chat goes back
    /// under its own chat's durable id (issue 2782), joined with anything
    /// kept there, so neither chat loses words and the other chat never
    /// shows them.
    func returnDraft(from source: ComposerDraftKey, toOwner owner: String) {
        let destination = ComposerDraftKey(dashboard: source.dashboard, profile: source.profile, sessionID: owner)
        guard source != destination, let draft = drafts[source] else { return }
        removeDraft(for: source)
        save(self.draft(for: destination).restoring(draft), for: destination, owner: owner)
    }

    func submissionBucket(for key: ComposerDraftKey) -> ComposerDraftSubmissionBucket {
        ComposerDraftSubmissionBucket(key: key, generation: generations[key])
    }

    func removeDraft(for key: ComposerDraftKey) {
        drafts.removeValue(forKey: key)
        generations.removeValue(forKey: key)
        owners.removeValue(forKey: key)
        order.removeAll { $0 == key }
    }

    func removeDraft(for bucket: ComposerDraftSubmissionBucket) {
        guard let generation = bucket.generation,
              generations[bucket.key] == generation else { return }
        removeDraft(for: bucket.key)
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
        for key in drafts.keys.filter({ $0.dashboard == dashboard }) {
            removeDraft(for: key)
        }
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
        drafts.removeAll()
        generations.removeAll()
        owners.removeAll()
        order.removeAll()
    }

    private func touch(_ key: ComposerDraftKey) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    /// The cap is each dashboard's: drafts outlive a switch, so one
    /// dashboard's never push out another's (#2708).
    private func evictIfNeeded(in dashboard: UUID?) {
        var held = order.filter { $0.dashboard == dashboard }
        while held.count > capacity {
            removeDraft(for: held.removeFirst())
        }
    }

    private func refreshGeneration(for key: ComposerDraftKey) {
        generations[key] = UUID()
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
            return ComposerDraftFile.Chat(key: key, draft: draft, owner: owners[key])
        }
        let file = ComposerDraftFile(chats: chats, roomTexts: roomTexts, roomFiles: roomFiles)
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
            if let owner = chat.owner, !owner.isEmpty { owners[chat.key] = owner }
            refreshGeneration(for: chat.key)
            order.append(chat.key)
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

        init(key: ComposerDraftKey, draft: ComposerDraft, owner: String?) {
            self.key = key
            text = draft.text
            attachments = draft.attachments
            replyAuthor = draft.replyReference?.authorName
            replyText = draft.replyReference?.text
            replyThreadID = draft.replyReference?.threadID
            replyQuotes = draft.replyReference?.quotes
            self.owner = owner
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

    var isEmpty: Bool { chats.isEmpty && roomTexts.isEmpty && roomFiles.isEmpty }
}
