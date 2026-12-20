import CryptoKit
import Foundation

/// What `GuestDownloads` needs of the session: an offer, a window of chunks at a time.
@MainActor
protocol GuestFetching: AnyObject {
    func fileWindow(offer: String, from: Int) async throws -> (GuestFileHead, [Int: Data])
}

extension GuestSession: GuestFetching {}

/// The files a guest is shown (guest access stage 3): each offer fetched in `guest.file` windows,
/// checked against the owner's sha256, and kept in `Caches/GuestFiles/<owner>/<offer>/<name>`;
/// a bot's picture in `avatars/<bot>-<revision>`. Leave and revoke wipe the owner's folder. The
/// desktop's twin is `src/main/guestDownloads.ts`.
@MainActor
final class GuestDownloads: ObservableObject {
    /// Windows in a row that bring nothing new before a fetch gives up.
    static let emptyWindows = 2

    enum Outcome: Equatable {
        case none
        case fetching(Double)
        case ready(URL)
        /// Gone, or not this guest's any more.
        case unavailable
        /// It didn't arrive whole, or didn't match its digest: a tap tries again.
        case failed
    }

    @Published private(set) var outcomes: [String: Outcome] = [:]
    /// Each bot's picture, once fetched, by bot id.
    @Published private(set) var avatars: [String: URL] = [:]

    private let owner: String
    private let root: URL
    private weak var session: GuestFetching?
    private var running: [String: Task<Void, Never>] = [:]
    /// Each bot's newest picture revision asked for.
    private var wantedAvatar: [String: String] = [:]

    init(owner: String, root: URL = GuestDownloads.defaultRoot, session: GuestFetching) {
        self.owner = owner
        self.root = root
        self.session = session
    }

    nonisolated static var defaultRoot: URL {
        (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("GuestFiles", isDirectory: true)
    }

    private var ownerFolder: URL { root.appendingPathComponent(owner, isDirectory: true) }
    private var avatarFolder: URL { ownerFolder.appendingPathComponent("avatars", isDirectory: true) }

    private func path(_ file: GuestFile) -> URL? {
        guard GuestFilesProtocol.isOfferID(file.offer) else { return nil }
        return ownerFolder.appendingPathComponent(file.offer, isDirectory: true)
            .appendingPathComponent(GuestFilesProtocol.safeName(file.name))
    }

    /// A file already kept here.
    func url(for file: GuestFile) -> URL? {
        guard let path = path(file), FileManager.default.fileExists(atPath: path.path) else { return nil }
        return path
    }

    func outcome(_ file: GuestFile) -> Outcome {
        if let url = url(for: file) { return .ready(url) }
        return outcomes[file.offer] ?? .none
    }

    /// Fetches an offer, once at a time; nothing when it's here or on its way.
    func fetch(_ file: GuestFile) async {
        if let url = url(for: file) {
            outcomes[file.offer] = .ready(url)
            return
        }
        if let task = running[file.offer] {
            await task.value
            return
        }
        guard let target = path(file) else {
            outcomes[file.offer] = .unavailable
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.download(file.offer, to: target)
            self.outcomes[file.offer] = outcome
        }
        running[file.offer] = task
        outcomes[file.offer] = .fetching(0)
        await task.value
        running.removeValue(forKey: file.offer)
    }

    /// A bot's picture: fetched once per revision; a new revision replaces the old one.
    func avatar(for bot: GuestBot) async -> URL? {
        guard let avatar = bot.avatar else { return nil }
        let safeBot = GuestFilesProtocol.safeName(bot.id)
        let revision = String(avatar.revision.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" })
        let target = avatarFolder.appendingPathComponent("\(safeBot)-\(revision)")
        // The newest revision asked for wins: an older one finishing late neither deletes it nor shows.
        // A request already replaced (its view's task cancelled) asks for nothing.
        guard !Task.isCancelled else { return avatars[bot.id] }
        wantedAvatar[bot.id] = revision
        if FileManager.default.fileExists(atPath: target.path) {
            avatars[bot.id] = target
            return target
        }
        let key = "avatar:" + bot.id + ":" + revision
        if let task = running[key] {
            await task.value
            return avatars[bot.id]
        }
        let task = Task { [weak self] in
            guard let self else { return }
            guard case .ready = await self.download(avatar.file, to: target) else { return }
            guard self.wantedAvatar[bot.id] == revision else {
                try? FileManager.default.removeItem(at: target)
                return
            }
            // Older revisions of this bot's picture go: exactly this bot's, never another bot whose id starts the same.
            let kept = (try? FileManager.default.contentsOfDirectory(atPath: self.avatarFolder.path)) ?? []
            for name in kept where name != target.lastPathComponent && Self.avatarBot(name) == safeBot {
                try? FileManager.default.removeItem(at: self.avatarFolder.appendingPathComponent(name))
            }
            self.avatars[bot.id] = target
        }
        running[key] = task
        await task.value
        running.removeValue(forKey: key)
        return avatars[bot.id]
    }

    /// The bot a kept picture's file name is for: everything before its revision.
    static func avatarBot(_ fileName: String) -> String? {
        guard let dash = fileName.lastIndex(of: "-") else { return nil }
        return String(fileName[..<dash])
    }

    /// Leave or revoke: everything kept for this owner goes.
    func wipe() {
        for task in running.values { task.cancel() }
        running = [:]
        outcomes = [:]
        avatars = [:]
        try? FileManager.default.removeItem(at: ownerFolder)
    }

    // MARK: - Helpers

    private func download(_ offer: String, to target: URL) async -> Outcome {
        guard let session else { return .failed }
        var chunks: [Int: Data] = [:]
        var head: GuestFileHead?
        var from = 0
        var empty = 0
        do {
            while true {
                let (answer, window) = try await session.fileWindow(offer: offer, from: from)
                if Task.isCancelled { return .failed }
                if let head, head.sha256 != answer.sha256 || head.of != answer.of { return .failed }  // the file changed under the offer
                head = answer
                let before = chunks.count
                for (i, data) in window where i >= 0 && i < answer.of { chunks[i] = data }
                if answer.of > 0 { outcomes[offer] = .fetching(Double(chunks.count) / Double(answer.of)) }
                guard let gap = (0..<answer.of).first(where: { chunks[$0] == nil }) else { break }
                empty = chunks.count == before ? empty + 1 : 0
                if empty >= Self.emptyWindows { return .failed }
                from = gap
            }
        } catch let error as GuestRequestError where ["gone", "not_yours", "no_offer"].contains(error.code) {
            return .unavailable
        } catch {
            return .failed
        }
        guard let head else { return .failed }
        var whole = Data(capacity: head.size)
        for i in 0..<head.of { whole.append(chunks[i] ?? Data()) }
        let digest = SHA256.hash(data: whole).map { String(format: "%02x", $0) }.joined()
        guard whole.count == head.size, digest == head.sha256 else { return .failed }
        if Task.isCancelled { return .failed }  // wiped (Leave or revoke) while it came: nothing is kept
        // Its own short name: a 255-byte file name with ".part" added would be too long to write.
        let part = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).part")
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try whole.write(to: part, options: .atomic)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.moveItem(at: part, to: target)
        } catch {
            try? FileManager.default.removeItem(at: part)
            return .failed
        }
        return .ready(target)
    }
}
