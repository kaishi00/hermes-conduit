import CryptoKit
import Foundation

/// What `GuestUploads` needs of the session: chunks out, and what the owner holds.
@MainActor
protocol GuestUploading: AnyObject {
    /// Still this owner's guest: not left, revoked or stopped.
    var isLive: Bool { get }
    /// Upload ids of accepted turns: their staged copies must never reload.
    var finishedUploadIDs: Set<String> { get }
    /// Accepted copies verified deleted from disk: their persisted tombstones can go.
    func finishedUploadsRemoved(_ ids: [String])
    func uploadChunk(upload: String, name: String, size: Int, sha256: String, i: Int, of: Int, data: Data) async throws
    func attach(upload: String) async throws -> GuestAttachState
}

extension GuestUploading {
    var isLive: Bool { true }
    var finishedUploadIDs: Set<String> { [] }
    func finishedUploadsRemoved(_ ids: [String]) {}
}

extension GuestSession: GuestUploading {}

enum GuestUploadError: Error, Equatable {
    /// Past 16 MB.
    case tooLarge
    /// An eleventh file on one send.
    case tooMany
    /// The file couldn't be read or copied.
    case unreadable
    /// The owner refused it, with its code (`upload_budget`, `bad_upload`, `too_large`, …).
    case refused(String)

    var code: String {
        switch self {
        case .tooLarge: "too_large"
        case .tooMany: "too_many"
        case .unreadable: "unreadable"
        case .refused(let code): code
        }
    }
}

/// A file picked, pasted or recorded for a send.
struct GuestUploadItem: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case staged
        case sending(sent: Int, of: Int)
        case stored
        case failed(code: String)
    }

    /// The upload id.
    let id: String
    let name: String
    let size: Int
    let kind: GuestFile.Kind
    /// The staged copy, for its thumbnail.
    let url: URL
    var state: State
    /// A voice message, sent as one (with its words) however often it's tried.
    var voice = false
    /// The phone's words for a voice message, when its recognition finished.
    var words: String?
}

/// A guest's files on their way to the owner (guest access stage 3): each is copied to
/// `root/<owner>/<upload>/` with a `state.json`, sent in `guest.upload` chunks, and asked after
/// with `guest.attach`, which says what's still missing. The copy and its state survive a
/// relaunch, so a send tried again sends only what the owner doesn't hold yet. The desktop's twin
/// is `src/main/guestUploads.ts`.
@MainActor
final class GuestUploads: ObservableObject {
    static let inFlight = 4
    static let rounds = 3

    @Published private(set) var items: [GuestUploadItem] = []

    private let owner: String
    let root: URL
    private weak var session: GuestUploading?
    private let now: () -> Date
    /// Told when the draft moves (a new chat got its id), so the shared upload cache follows it.
    private let onDraftChange: ((String, String) -> Void)?
    /// Finished-copy tombstones already reported to the session by this object.
    private var finishedReported: Set<String> = []

    struct SavedState: Codable, Equatable, Sendable {
        let name: String
        let size: Int
        let sha256: String
        let at: Date
        /// Some chunk went: next time, ask the owner what it holds first.
        var sent: Bool?
        /// The draft it was picked for (`draftKey(chat:bot:)`), so the chat opened again, or after a
        /// relaunch, shows it still waiting to go.
        var draft: String?
        /// A voice message, and its words: a send tried again sends it as one.
        var voice: Bool?
        var words: String?
        /// The bot it was picked for, and which sharing of it (`GuestSession.share(of:)`): it's only
        /// ever shown under that one.
        var bot: String?
        var share: String?
    }

    /// The draft these files belong to; nil keeps them only while this object lives.
    private(set) var draft: String?
    /// The bot that draft is for, and which sharing of it.
    let bot: String?
    private let share: String?
    /// That sharing ended: nothing more is kept here, a copy still being made included.
    private var dropped = false

    init(owner: String, root: URL = GuestUploads.defaultRoot, session: GuestUploading, draft: String? = nil, bot: String? = nil, share: String? = nil,
         now: @escaping () -> Date = Date.init, onDraftChange: ((String, String) -> Void)? = nil) {
        self.owner = owner
        self.root = root
        self.session = session
        self.draft = draft
        self.bot = bot
        self.share = share
        self.now = now
        self.onDraftChange = onDraftChange
        // An accepted or closed turn's copies are gone: never reload them as staged.
        let finished = session.finishedUploadIDs
        if !finished.isEmpty {
            Self.removeSaved(owner: owner, root: root, ids: Array(finished))
            let gone = finished.filter { !Self.exists(owner: owner, root: root, id: $0) }
            if !gone.isEmpty {
                finishedReported.formUnion(gone)
                session.finishedUploadsRemoved(Array(gone))
            }
        }
        if let draft {
            items = Self.saved(in: ownerFolder, draft: draft, share: share, since: now().addingTimeInterval(-GuestFilesProtocol.uploadTTL),
                               excluding: finished)
        }
    }

    /// A chat's draft, or a new chat's with one bot.
    nonisolated static func draftKey(chat: String?, bot: String) -> String {
        chat.map { "chat:" + $0 } ?? "new:" + bot
    }

    /// The files a quit or a closed chat left in this draft, oldest first.
    private static func saved(in ownerFolder: URL, draft: String, share: String?, since cutoff: Date, excluding: Set<String> = []) -> [GuestUploadItem] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let folders = (try? FileManager.default.contentsOfDirectory(at: ownerFolder, includingPropertiesForKeys: nil)) ?? []
        let found: [(Date, GuestUploadItem)] = folders.compactMap { dir in
            let upload = dir.lastPathComponent
            let file = dir.appendingPathComponent("data")
            guard GuestFilesProtocol.isUploadID(upload), !excluding.contains(upload),
                  let raw = try? Data(contentsOf: dir.appendingPathComponent("state.json")),
                  let state = try? decoder.decode(SavedState.self, from: raw),
                  state.draft == draft, state.share == share, state.at >= cutoff, FileManager.default.fileExists(atPath: file.path) else { return nil }
            return (state.at, GuestUploadItem(id: upload, name: state.name, size: state.size,
                                              kind: GuestFilesProtocol.kind(ofName: state.name), url: file, state: .staged,
                                              voice: state.voice == true, words: state.words))
        }
        return Array(found.sorted { $0.0 == $1.0 ? $0.1.id < $1.1.id : $0.0 < $1.0 }.map(\.1).prefix(GuestFilesProtocol.maxFilesPerSend))
    }

    nonisolated static var defaultRoot: URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("GuestUploads", isDirectory: true)
    }

    private var ownerFolder: URL { root.appendingPathComponent(owner, isDirectory: true) }

    private func folder(_ upload: String) -> URL { ownerFolder.appendingPathComponent(upload, isDirectory: true) }

    /// Copies a file for a send and hashes it, off the main actor: a 16 MB recording never blocks the UI.
    /// Throws past 16 MB, or for an eleventh file.
    @discardableResult
    func stage(_ url: URL, name: String, voice: Bool = false, words: String? = nil) async throws -> GuestUploadItem {
        guard items.count < GuestFilesProtocol.maxFilesPerSend else { throw GuestUploadError.tooMany }
        let upload = GuestFilesProtocol.newUploadID(now: now())
        let safe = GuestFilesProtocol.safeName(name)
        let dir = folder(upload)
        let at = now()
        let prepared = try await Task.detached(priority: .userInitiated) { () throws -> (size: Int, digest: String) in
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes?[.size] as? Int, size > GuestFilesProtocol.maxFileBytes { throw GuestUploadError.tooLarge }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { throw GuestUploadError.unreadable }
            return (data.count, try Self.keep(data, in: dir))
        }.value
        // Left or revoked while it copied: the owner's folder stays gone.
        guard session?.isLive == true, !dropped else {
            try? FileManager.default.removeItem(at: dir)
            throw CancellationError()
        }
        // Another copy may have staged while this one copied: never more than ten.
        guard items.count < GuestFilesProtocol.maxFilesPerSend else {
            try? FileManager.default.removeItem(at: dir)
            throw GuestUploadError.tooMany
        }
        return try add(upload, name: safe, size: prepared.size, digest: prepared.digest, at: at, voice: voice, words: words)
    }

    /// A paste too long for the message, as a text file for the send. It's kept before this
    /// returns (a few milliseconds a megabyte), so a Send right after the paste takes it along.
    /// The limits are a picked file's: 16 MB each, ten a send.
    @discardableResult
    func stagePaste(_ text: String) throws -> GuestUploadItem {
        guard session?.isLive == true, !dropped else { throw CancellationError() }
        guard items.count < GuestFilesProtocol.maxFilesPerSend else { throw GuestUploadError.tooMany }
        let data = Data(text.utf8)
        let at = now()
        let upload = GuestFilesProtocol.newUploadID(now: at)
        let digest = try Self.keep(data, in: folder(upload))
        return try add(upload, name: PastedText.filename(now: at), size: data.count, digest: digest, at: at)
    }

    /// Writes a file's copy into its folder; its SHA-256. Leaves no folder behind when it can't.
    nonisolated private static func keep(_ data: Data, in dir: URL) throws -> String {
        guard data.count <= GuestFilesProtocol.maxFileBytes else { throw GuestUploadError.tooLarge }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: dir.appendingPathComponent("data"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw GuestUploadError.unreadable
        }
        return digest
    }

    /// Puts a copy already in its folder on the draft.
    private func add(_ upload: String, name: String, size: Int, digest: String, at: Date,
                     voice: Bool = false, words: String? = nil) throws -> GuestUploadItem {
        let dir = folder(upload)
        // The draft may have moved (a new chat got its id) while it copied: save where it belongs now.
        let state = SavedState(name: name, size: size, sha256: digest, at: at, sent: nil, draft: draft,
                               voice: voice ? true : nil, words: voice ? words : nil, bot: bot, share: share)
        do {
            try write(state, to: upload)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw GuestUploadError.unreadable
        }
        let item = GuestUploadItem(id: upload, name: name, size: size, kind: GuestFilesProtocol.kind(ofName: name),
                                   url: dir.appendingPathComponent("data"), state: .staged,
                                   voice: voice, words: voice ? words : nil)
        items.append(item)
        return item
    }

    /// A new chat got its id: the files waiting in its draft move with it.
    func move(to newDraft: String) {
        guard newDraft != draft else { return }
        let old = draft
        draft = newDraft
        for item in items {
            guard var state = read(item.id) else { continue }
            state.draft = newDraft
            try? write(state, to: item.id)
        }
        if let old { onDraftChange?(old, newDraft) }
    }

    /// Takes a file off the draft and deletes its copy.
    func remove(_ id: String) {
        items.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: folder(id))
    }

    /// The draft's files, for a send that failed: kept to send again.
    func restore(_ restored: [GuestUploadItem]) {
        for item in restored where !items.contains(where: { $0.id == item.id }) && FileManager.default.fileExists(atPath: item.url.path) {
            var kept = item
            kept.state = .staged
            items.append(kept)
        }
    }

    /// Stores each upload with the owner, resuming from what it holds. Refs come back only when
    /// every one is stored; the first refusal fails its item and the rest wait.
    func storeAll(_ ids: [String]) async -> Result<[GuestUploadRef], GuestUploadError> {
        var refs: [GuestUploadRef] = []
        for id in ids {
            do {
                refs.append(try await store(id))
                setState(id, .stored)
            } catch let error as GuestUploadError {
                setState(id, .failed(code: error.code))
                return .failure(error)
            } catch let error as GuestRequestError {
                setState(id, .failed(code: error.code))
                return .failure(.refused(error.code))
            } catch {
                setState(id, .failed(code: "unavailable"))
                return .failure(.refused("unavailable"))
            }
        }
        return .success(refs)
    }

    /// A send the owner accepted: its copies go.
    func finished(_ ids: [String]) {
        for id in ids { remove(id) }
    }

    /// Deletes staged copies by upload id from the owner's folder, for drafts with no open chat.
    nonisolated static func removeSaved(owner: String, root: URL = GuestUploads.defaultRoot, ids: [String]) {
        let folder = root.appendingPathComponent(owner, isDirectory: true)
        for id in ids where GuestFilesProtocol.isUploadID(id) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(id, isDirectory: true))
        }
    }

    /// Its bot isn't shared any more.
    func drop() {
        dropped = true
        finished(items.map(\.id))
    }

    /// The owner stopped sharing some bots: what was picked for them is deleted. A copy from before
    /// bots were noted stays until the sweep, shown to no later sharing.
    nonisolated static func dropBots(except kept: Set<String>, owner: String, root: URL) {
        struct Picked: Decodable { let bot: String? }
        let folder = root.appendingPathComponent(owner, isDirectory: true)
        let dirs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            guard let raw = try? Data(contentsOf: dir.appendingPathComponent("state.json")),
                  let bot = (try? JSONDecoder().decode(Picked.self, from: raw))?.bot, !kept.contains(bot) else { continue }
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Whether a staged copy for `id` is still on disk under the owner's folder.
    nonisolated static func exists(owner: String, root: URL = GuestUploads.defaultRoot, id: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(owner, isDirectory: true)
            .appendingPathComponent(id, isDirectory: true).path)
    }

    /// At launch: what a quit left for more than a day is gone on the owner's side too.
    func sweep(now moment: Date? = nil) {
        let finished = session?.finishedUploadIDs ?? []
        if !finished.isEmpty {
            Self.removeSaved(owner: owner, root: root, ids: Array(finished))
            let gone = finished.filter { !Self.exists(owner: owner, root: root, id: $0) && !finishedReported.contains($0) }
            if !gone.isEmpty {
                finishedReported.formUnion(gone)
                session?.finishedUploadsRemoved(Array(gone))
            }
        }
        let cutoff = (moment ?? now()).addingTimeInterval(-GuestFilesProtocol.uploadTTL)
        let folders = (try? FileManager.default.contentsOfDirectory(at: ownerFolder, includingPropertiesForKeys: nil)) ?? []
        for dir in folders {
            let at = read(dir.lastPathComponent)?.at
                ?? ((try? FileManager.default.attributesOfItem(atPath: dir.path))?[.modificationDate] as? Date) ?? .distantPast
            if at < cutoff { try? FileManager.default.removeItem(at: dir) }
        }
    }

    /// Leave or revoke: every upload kept for this owner goes.
    func wipe() {
        items = []
        try? FileManager.default.removeItem(at: ownerFolder)
    }

    // MARK: - Helpers

    private func store(_ upload: String) async throws -> GuestUploadRef {
        guard let session, var state = read(upload),
              let data = try? Data(contentsOf: folder(upload).appendingPathComponent("data"), options: .mappedIfSafe),
              data.count == state.size else { throw GuestUploadError.refused("upload_incomplete") }
        let of = GuestFilesProtocol.chunkCount(size: state.size)
        var owed: [Int]?
        if state.sent == true {
            // Sent before (a quit, or a send that didn't take): ask the owner what it still needs first.
            switch try await held(session, upload) {
            case .stored?: return GuestUploadRef(upload: upload, name: state.name)
            case .missing(let missing)?:
                let remaining = missing.filter { $0 < of }
                // "Not stored, nothing missing" means the owner holds it whole.
                if remaining.isEmpty { return GuestUploadRef(upload: upload, name: state.name) }
                owed = remaining
            case nil: owed = nil
            }
        } else {
            // Marked before the first chunk goes, so a quit partway through asks the owner what it holds.
            state.sent = true
            try? write(state, to: upload)
        }
        for _ in 0..<Self.rounds {
            let chunks = (owed?.isEmpty == false ? owed! : Array(0..<of))
            try await send(chunks, of: of, upload: upload, state: state, data: data, session: session)
            switch try await held(session, upload) {
            case .stored?: return GuestUploadRef(upload: upload, name: state.name)
            case .missing(let missing)?:
                let remaining = missing.filter { $0 < of }
                if remaining.isEmpty { return GuestUploadRef(upload: upload, name: state.name) }
                owed = remaining
            case nil: owed = nil
            }
        }
        throw GuestUploadError.refused("bad_upload")
    }

    /// What the owner holds; nil when it has none of it (`no_upload`).
    private func held(_ session: GuestUploading, _ upload: String) async throws -> GuestAttachState? {
        do {
            return try await session.attach(upload: upload)
        } catch let error as GuestRequestError where error.code == "no_upload" {
            return nil
        }
    }

    private func send(_ chunks: [Int], of: Int, upload: String, state: SavedState, data: Data, session: GuestUploading) async throws {
        var sent = 0
        setState(upload, .sending(sent: 0, of: of))
        try await withThrowingTaskGroup(of: Void.self) { group in
            var queue = chunks[...]
            func next() -> Bool {
                guard let i = queue.popFirst() else { return false }
                let start = i * GuestFilesProtocol.chunkBytes
                let piece = data.subdata(in: start..<min(state.size, start + GuestFilesProtocol.chunkBytes))
                group.addTask { @MainActor in
                    try await session.uploadChunk(upload: upload, name: state.name, size: state.size, sha256: state.sha256,
                                                  i: i, of: of, data: piece)
                }
                return true
            }
            for _ in 0..<Self.inFlight where next() {}
            while try await group.next() != nil {
                sent += 1
                setState(upload, .sending(sent: of - chunks.count + sent, of: of))
                _ = next()
            }
        }
    }

    private func setState(_ id: String, _ state: GuestUploadItem.State) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = state
    }

    private func read(_ upload: String) -> SavedState? {
        guard GuestFilesProtocol.isUploadID(upload),
              let data = try? Data(contentsOf: folder(upload).appendingPathComponent("state.json")) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(SavedState.self, from: data)
    }

    private func write(_ state: SavedState, to upload: String) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(state).write(to: folder(upload).appendingPathComponent("state.json"), options: .atomic)
    }
}
