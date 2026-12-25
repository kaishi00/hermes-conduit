//
//  GuestAccessTests+Uploads.swift
//  ConduitTests
//
//  Guest access stage 3: a guest's files to the owner (GuestUploads) and the
//  owner's files to the guest (GuestDownloads), against fakes of the session.
//  The desktop's test/guestUploads.test.ts and guestDownloads.test.ts run the
//  same cases.
//

import CryptoKit
import XCTest
@testable import Conduit

@MainActor
final class GuestFakeUploadOwner: GuestUploading {
    var held: [String: Set<Int>] = [:]
    var chunks: [(upload: String, i: Int, size: Int)] = []
    var attaches = 0
    var of = 1
    /// Chunks lost on their way, once each.
    var drop: Set<Int> = []
    /// A chunk whose send fails (a quit or a drop partway through).
    var failAt: Int?
    var refuse: String?
    /// Every chunk is lost.
    var dropAll = false
    /// The owner holds the whole file but answers "not stored, nothing missing".
    var emptyMissingInsteadOfStored = false
    var live = true
    var isLive: Bool { live }
    /// Upload ids of accepted turns: their saved copies are pruned on load.
    var finishedUploadIDs: Set<String> = []
    /// Tombstone ids reported cleared after their copies were verified gone.
    var finishedReported: [String] = []

    func finishedUploadsRemoved(_ ids: [String]) { finishedReported.append(contentsOf: ids) }

    func uploadChunk(upload: String, name: String, size: Int, sha256: String, i: Int, of: Int, data: Data) async throws {
        if i == failAt { throw GuestRequestError(code: "unreachable") }
        chunks.append((upload, i, data.count))
        self.of = of
        if dropAll || drop.remove(i) != nil { return }
        held[upload, default: []].insert(i)
    }

    func attach(upload: String) async throws -> GuestAttachState {
        attaches += 1
        if let refuse { throw GuestRequestError(code: refuse) }
        // As the plugin answers an upload none of whose chunks came.
        guard let have = held[upload] else { throw GuestRequestError(code: "no_upload") }
        let missing = (0..<of).filter { !have.contains($0) }
        if missing.isEmpty {
            return emptyMissingInsteadOfStored ? .missing([]) : .stored(size: 0, name: "x")
        }
        return .missing(missing)
    }
}

@MainActor
final class GuestFakeFileOwner: GuestFetching {
    var bytes: Data
    var requests: [Int] = []
    var refuse: String?
    /// Chunk indexes a window leaves out, once each.
    var skip: Set<Int> = []
    var digest: String?

    init(bytes: Data) { self.bytes = bytes }

    func fileWindow(offer: String, from: Int) async throws -> (GuestFileHead, [Int: Data]) {
        requests.append(from)
        if let refuse { throw GuestRequestError(code: refuse) }
        let of = GuestFilesProtocol.chunkCount(size: bytes.count)
        let sha = digest ?? SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        var window: [Int: Data] = [:]
        for i in from..<min(of, from + GuestFilesProtocol.fileWindow) {
            if skip.remove(i) != nil { continue }
            let start = i * GuestFilesProtocol.chunkBytes
            window[i] = bytes.subdata(in: start..<min(bytes.count, start + GuestFilesProtocol.chunkBytes))
        }
        return (GuestFileHead(offer: offer, name: "f.bin", size: bytes.count, mime: "application/octet-stream", sha256: sha, of: of, from: from), window)
    }
}

extension GuestAccessTests {
    static func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("guest-tests-" + UUID().uuidString, isDirectory: true)
    }

    static func sampleFile(_ count: Int, name: String = "menu.jpg") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + name)
        try Data((0..<count).map { UInt8($0 % 251) }).write(to: url)
        return url
    }

    static let owner = "ownerInbox0123456789abcdefghijklmnopqrstuvw"

    // MARK: - Uploads

    /// A copy that finishes after Leave or revoke keeps nothing.
    @MainActor
    func testNoCopiesAreKeptAfterLeave() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeUploadOwner()
        owner.live = false
        let uploads = GuestUploads(owner: Self.owner, root: root, session: owner)
        do {
            _ = try await uploads.stage(try Self.sampleFile(10), name: "a.png")
            XCTFail("staged")
        } catch {}
        XCTAssertTrue(uploads.items.isEmpty)
        let left = (try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(Self.owner), includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(left.isEmpty)
    }

    @MainActor
    func testStageCopiesAndHashes() async throws {
        let root = Self.tempRoot()
        // GuestUploads holds its session weakly: the test keeps it.
        let owner = GuestFakeUploadOwner()
        let uploads = GuestUploads(owner: Self.owner, root: root, session: owner)
        let source = try Self.sampleFile(200_000)
        let item = try await uploads.stage(source, name: "menu.jpg")
        XCTAssertTrue(GuestFilesProtocol.isUploadID(item.id))
        XCTAssertEqual(item.kind, .image)
        XCTAssertEqual(GuestFilesProtocol.chunkCount(size: item.size), 3)
        let state = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(Self.owner)
            .appendingPathComponent(item.id).appendingPathComponent("state.json"))) as? [String: Any]
        let expected = SHA256.hash(data: try Data(contentsOf: source)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(state?["sha256"] as? String, expected)
        withExtendedLifetime(owner) {}
    }

    @MainActor
    func testStageRefusesPast16MB() async throws {
        let uploads = GuestUploads(owner: Self.owner, root: Self.tempRoot(), session: GuestFakeUploadOwner())
        let big = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(count: GuestFilesProtocol.maxFileBytes + 1).write(to: big)
        do {
            _ = try await uploads.stage(big, name: "big.bin")
            XCTFail("staged")
        } catch {
            XCTAssertEqual(error as? GuestUploadError, .tooLarge)
        }
    }

    @MainActor
    func testTenFilesIsTheMostOnASend() async throws {
        let owner = GuestFakeUploadOwner()
        let uploads = GuestUploads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        let source = try Self.sampleFile(10)
        for _ in 0..<10 { try await uploads.stage(source, name: "p.png") }
        do {
            _ = try await uploads.stage(source, name: "p.png")
            XCTFail("staged an eleventh")
        } catch {
            XCTAssertEqual(error as? GuestUploadError, .tooMany)
        }
        withExtendedLifetime(owner) {}
    }

    @MainActor
    func testStoreSendsEveryChunkThenAttaches() async throws {
        let owner = GuestFakeUploadOwner()
        let uploads = GuestUploads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        let item = try await uploads.stage(try Self.sampleFile(200_000), name: "menu.jpg")
        let result = await uploads.storeAll([item.id])
        XCTAssertEqual(try result.get(), [GuestUploadRef(upload: item.id, name: "menu.jpg")])
        XCTAssertEqual(owner.chunks.map(\.i).sorted(), [0, 1, 2])
        XCTAssertEqual(owner.chunks.first { $0.i == 2 }?.size, 200_000 - 2 * GuestFilesProtocol.chunkBytes)
        XCTAssertEqual(owner.attaches, 1)
        XCTAssertEqual(uploads.items.first?.state, .stored)
    }

    @MainActor
    func testAResumedUploadSendsOnlyMissingChunks() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeUploadOwner()
        let first = GuestUploads(owner: Self.owner, root: root, session: owner)
        let item = try await first.stage(try Self.sampleFile(200_000), name: "menu.jpg")
        owner.failAt = 1
        if case .success = await first.storeAll([item.id]) { XCTFail("stored") }
        // A relaunch: a new GuestUploads over the same folder asks the owner what it holds first.
        owner.failAt = nil
        owner.held[item.id] = [0, 2]
        owner.of = 3
        owner.chunks = []
        let relaunched = GuestUploads(owner: Self.owner, root: root, session: owner)
        let stored = await relaunched.storeAll([item.id])
        XCTAssertNoThrow(try stored.get())
        XCTAssertEqual(owner.chunks.map(\.i), [1])
    }

    @MainActor
    func testADraftsFilesComeBackAfterARelaunch() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeUploadOwner()
        let first = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1")
        let menu = try await first.stage(try Self.sampleFile(10), name: "menu.jpg")
        let notes = try await first.stage(try Self.sampleFile(20, name: "notes.pdf"), name: "notes.pdf")
        let relaunched = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1")
        XCTAssertEqual(relaunched.items.map(\.id), [menu.id, notes.id])
        XCTAssertEqual(relaunched.items.map(\.state), [.staged, .staged])
        XCTAssertTrue(GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_2").items.isEmpty)
        // A sent file is gone from the draft.
        relaunched.finished([menu.id])
        XCTAssertEqual(GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1").items.map(\.id), [notes.id])
    }

    /// Killed after the owner stored the files but before the message went (issue 5051): they're back on the
    /// draft, and sending them again names what the owner holds without uploading a byte.
    @MainActor
    func testFilesStoredBeforeAKillComeBackAndGoWithoutUploadingAgain() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeUploadOwner()
        let first = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1")
        let item = try await first.stage(try Self.sampleFile(200_000), name: "menu.jpg")
        let voice = try await first.stage(try Self.sampleFile(10, name: "voice.m4a"), name: "voice.m4a", voice: true, words: "Two of these")
        _ = try await first.storeAll([item.id]).get()
        owner.chunks = []
        let relaunched = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1")
        XCTAssertEqual(relaunched.items.map(\.id), [item.id, voice.id])
        XCTAssertEqual(relaunched.items.last?.words, "Two of these")
        let refs = try await relaunched.storeAll([item.id]).get()
        XCTAssertEqual(refs.map(\.upload), [item.id])
        XCTAssertTrue(owner.chunks.isEmpty)
        // Taken off the draft instead, its copy goes at once, not in a day.
        relaunched.remove(item.id)
        XCTAssertFalse(GuestUploads.exists(owner: Self.owner, root: root, id: item.id))
    }

    @MainActor
    func testANewChatsDraftMovesWithItsID() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeUploadOwner()
        let uploads = GuestUploads(owner: Self.owner, root: root, session: owner, draft: GuestUploads.draftKey(chat: nil, bot: "furina"))
        let item = try await uploads.stage(try Self.sampleFile(10), name: "a.png")
        uploads.move(to: GuestUploads.draftKey(chat: "c_9", bot: "furina"))
        XCTAssertEqual(GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_9").items.map(\.id), [item.id])
        XCTAssertTrue(GuestUploads(owner: Self.owner, root: root, session: owner, draft: "new:furina").items.isEmpty)
    }

    @MainActor
    func testARefusalFailsTheItemWithItsCode() async throws {
        let owner = GuestFakeUploadOwner()
        owner.refuse = "upload_budget"
        let uploads = GuestUploads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        let item = try await uploads.stage(try Self.sampleFile(10), name: "a.png")
        let result = await uploads.storeAll([item.id])
        guard case .failure(let error) = result else { return XCTFail("stored") }
        XCTAssertEqual(error, .refused("upload_budget"))
        XCTAssertEqual(uploads.items.first?.state, .failed(code: "upload_budget"))
    }

    @MainActor
    func testAnUploadThatNeverArrivesIsBadUpload() async throws {
        let owner = GuestFakeUploadOwner()
        owner.dropAll = true
        let uploads = GuestUploads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        let item = try await uploads.stage(try Self.sampleFile(10), name: "a.png")
        let result = await uploads.storeAll([item.id])
        guard case .failure(let error) = result else { return XCTFail("stored") }
        XCTAssertEqual(error, .refused("bad_upload"))
        XCTAssertEqual(owner.chunks.count, GuestUploads.rounds)
    }

    /// "Not stored, nothing missing" is stored whole: no second round of chunks.
    @MainActor
    func testAMissingNothingAttachDoesNotResendChunks() async throws {
        let owner = GuestFakeUploadOwner()
        owner.emptyMissingInsteadOfStored = true
        let uploads = GuestUploads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        let item = try await uploads.stage(try Self.sampleFile(10), name: "a.png")
        let result = await uploads.storeAll([item.id])
        XCTAssertNoThrow(try result.get())
        XCTAssertEqual(owner.chunks.count, 1)
        XCTAssertEqual(owner.attaches, 1)
    }

    /// A resumed upload whose owner reports "not stored, nothing missing" is already held.
    @MainActor
    func testAResumedUploadWithNothingMissingSendsNoChunks() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeUploadOwner()
        let first = GuestUploads(owner: Self.owner, root: root, session: owner)
        let item = try await first.stage(try Self.sampleFile(200_000), name: "menu.jpg")
        owner.failAt = 0
        _ = await first.storeAll([item.id])
        owner.failAt = nil
        owner.of = 3
        owner.held[item.id] = [0, 1, 2]
        owner.chunks = []
        owner.attaches = 0
        owner.emptyMissingInsteadOfStored = true
        let relaunched = GuestUploads(owner: Self.owner, root: root, session: owner)
        let stored = await relaunched.storeAll([item.id])
        XCTAssertNoThrow(try stored.get())
        XCTAssertTrue(owner.chunks.isEmpty)
        XCTAssertEqual(owner.attaches, 1)
    }

    /// Once a finished copy is actually gone, the next sweep reports its tombstone cleared.
    @MainActor
    func testSweepReportsClearedFinishedTombstones() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeUploadOwner()
        let first = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1")
        let item = try await first.stage(try Self.sampleFile(10), name: "a.png")
        let ownerFolder = root.appendingPathComponent(Self.owner, isDirectory: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ownerFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ownerFolder.path) }
        owner.finishedUploadIDs = [item.id]
        let blocked = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownerFolder.appendingPathComponent(item.id).path))
        XCTAssertTrue(owner.finishedReported.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ownerFolder.path)
        blocked.sweep()
        XCTAssertEqual(owner.finishedReported, [item.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownerFolder.appendingPathComponent(item.id).path))
    }

    @MainActor
    func testSweepDropsFoldersOlderThanADay() async throws {
        let root = Self.tempRoot()
        var clock = Date(timeIntervalSince1970: 1_797_600_000)
        let owner = GuestFakeUploadOwner()
        let uploads = GuestUploads(owner: Self.owner, root: root, session: owner, now: { clock })
        let old = try await uploads.stage(try Self.sampleFile(10), name: "old.png")
        clock = clock.addingTimeInterval(25 * 3600)
        let fresh = try await uploads.stage(try Self.sampleFile(10), name: "new.png")
        uploads.sweep()
        let left = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(Self.owner).path)
        XCTAssertEqual(left, [fresh.id])
        XCTAssertFalse(left.contains(old.id))
        withExtendedLifetime(owner) {}
    }

    /// A saved copy whose turn was accepted is pruned when the draft loads again, never staged.
    @MainActor
    func testSavedCopiesOfFinishedTurnsArePrunedOnLoad() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeUploadOwner()
        let first = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1")
        let item = try await first.stage(try Self.sampleFile(10), name: "a.png")
        owner.finishedUploadIDs = [item.id]
        let relaunched = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1")
        XCTAssertTrue(relaunched.items.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(Self.owner)
            .appendingPathComponent(item.id).path))
    }

    /// A surviving finished copy is excluded before the ten-file limit, so it doesn't push an unsent file out.
    @MainActor
    func testAFinishedCopyDoesNotCountAgainstThePerDraftLimit() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeUploadOwner()
        let t0 = Date(timeIntervalSince1970: 1_797_600_000)
        let first = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1", now: { t0 })
        let finished = try await first.stage(try Self.sampleFile(10), name: "a.png")
        let later = t0.addingTimeInterval(10)
        let other = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_2", now: { later })
        var unsent: [String] = []
        for _ in 0..<GuestFilesProtocol.maxFilesPerSend {
            unsent.append(try await other.stage(try Self.sampleFile(10), name: "b.png").id)
        }
        other.move(to: "chat:c_1")
        let ownerFolder = root.appendingPathComponent(Self.owner, isDirectory: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ownerFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ownerFolder.path) }
        owner.finishedUploadIDs = [finished.id]
        let relaunched = GuestUploads(owner: Self.owner, root: root, session: owner, draft: "chat:c_1", now: { later })
        XCTAssertEqual(relaunched.items.count, GuestFilesProtocol.maxFilesPerSend)
        XCTAssertFalse(relaunched.items.map(\.id).contains(finished.id))
        XCTAssertEqual(Set(relaunched.items.map(\.id)), Set(unsent))
        withExtendedLifetime((first, other)) {}
    }

    // MARK: - Downloads

    static func offer(_ size: Int = 10) -> GuestFile {
        GuestFile(offer: "f." + String(repeating: "c", count: 32), name: "chart.png", size: size, mime: "image/png", kind: .image)
    }

    @MainActor
    func testThreeWindowsJoinAndCheck() async throws {
        let bytes = Data((0..<(40 * GuestFilesProtocol.chunkBytes - 5)).map { UInt8($0 % 253) })
        let owner = GuestFakeFileOwner(bytes: bytes)
        let downloads = GuestDownloads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        let file = Self.offer(bytes.count)
        await downloads.fetch(file)
        XCTAssertEqual(owner.requests, [0, 16, 32])
        guard case .ready(let url) = downloads.outcome(file) else { return XCTFail("\(downloads.outcome(file))") }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    @MainActor
    func testADigestMismatchKeepsNothing() async throws {
        let owner = GuestFakeFileOwner(bytes: Data(repeating: 7, count: 100))
        owner.digest = String(repeating: "0", count: 64)
        let root = Self.tempRoot()
        let downloads = GuestDownloads(owner: Self.owner, root: root, session: owner)
        let file = Self.offer(100)
        await downloads.fetch(file)
        XCTAssertEqual(downloads.outcome(file), .failed)
        let folder = root.appendingPathComponent(Self.owner).appendingPathComponent(file.offer)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [], [])
        owner.digest = nil
        await downloads.fetch(file)
        XCTAssertEqual(owner.requests, [0, 0])
        guard case .ready = downloads.outcome(file) else { return XCTFail("not fetched again") }
    }

    @MainActor
    func testGoneOfferSaysNoLongerAvailable() async throws {
        for code in ["gone", "not_yours"] {
            let owner = GuestFakeFileOwner(bytes: Data([1]))
            owner.refuse = code
            let downloads = GuestDownloads(owner: Self.owner, root: Self.tempRoot(), session: owner)
            await downloads.fetch(Self.offer(1))
            XCTAssertEqual(downloads.outcome(Self.offer(1)), .unavailable, code)
        }
    }

    @MainActor
    func testTwoFetchesOfOneOfferMakeOneRequestChain() async throws {
        let owner = GuestFakeFileOwner(bytes: Data(repeating: 3, count: 50))
        let downloads = GuestDownloads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        async let one: Void = downloads.fetch(Self.offer(50))
        async let two: Void = downloads.fetch(Self.offer(50))
        _ = await (one, two)
        XCTAssertEqual(owner.requests, [0])
    }

    @MainActor
    func testAMissingChunkInAWindowAsksFromIt() async throws {
        let bytes = Data((0..<(16 * GuestFilesProtocol.chunkBytes)).map { UInt8($0 % 251) })
        let owner = GuestFakeFileOwner(bytes: bytes)
        owner.skip = [7]
        let downloads = GuestDownloads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        await downloads.fetch(Self.offer(bytes.count))
        XCTAssertEqual(owner.requests, [0, 7])
        guard case .ready = downloads.outcome(Self.offer(bytes.count)) else { return XCTFail("not ready") }
    }

    @MainActor
    func testWipeRemovesTheOwnersFolder() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeFileOwner(bytes: Data([1, 2]))
        let downloads = GuestDownloads(owner: Self.owner, root: root, session: owner)
        await downloads.fetch(Self.offer(2))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(Self.owner).path))
        downloads.wipe()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(Self.owner).path))
    }

    @MainActor
    func testAvatarIsFetchedOncePerRevision() async throws {
        let owner = GuestFakeFileOwner(bytes: Data([9, 9]))
        let downloads = GuestDownloads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        let bot = GuestBot(id: "furina", name: "Furina", avatar: .init(file: "f." + String(repeating: "d", count: 32), revision: "png:1:2"))
        let first = await downloads.avatar(for: bot)
        let second = await downloads.avatar(for: bot)
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second)
        XCTAssertEqual(owner.requests, [0])
    }

    @MainActor
    func testANewRevisionReplacesTheOldPicture() async throws {
        let root = Self.tempRoot()
        let owner = GuestFakeFileOwner(bytes: Data([9, 9]))
        let downloads = GuestDownloads(owner: Self.owner, root: root, session: owner)
        let offer = "f." + String(repeating: "d", count: 32)
        let old = await downloads.avatar(for: GuestBot(id: "work", name: "Work", avatar: .init(file: offer, revision: "png:1:2")))
        let neighbor = await downloads.avatar(for: GuestBot(id: "work-2", name: "Work 2", avatar: .init(file: offer, revision: "png:1:2")))
        let new = await downloads.avatar(for: GuestBot(id: "work", name: "Work", avatar: .init(file: offer, revision: "png:3:4")))
        XCTAssertNotNil(new)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(old).path))
        // Another bot whose id starts the same keeps its picture.
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(neighbor).path))
    }

    /// A picture that couldn't be fetched isn't asked for again until the owner changes it.
    @MainActor
    func testAFailedAvatarIsNotAskedAgain() async throws {
        let owner = GuestFakeFileOwner(bytes: Data([1]))
        owner.refuse = "gone"
        let downloads = GuestDownloads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        let bot = GuestBot(id: "furina", name: "Furina", avatar: .init(file: "f." + String(repeating: "d", count: 32), revision: "png:1:2"))
        let first = await downloads.avatar(for: bot)
        let second = await downloads.avatar(for: bot)
        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(owner.requests, [0])
    }

    @MainActor
    func testNoAvatarKeepsTheStarterFace() async throws {
        let owner = GuestFakeFileOwner(bytes: Data([1]))
        let downloads = GuestDownloads(owner: Self.owner, root: Self.tempRoot(), session: owner)
        let picture = await GuestBotAvatar.picture(for: GuestBot(id: "furina", name: "Furina"), downloads: downloads)
        XCTAssertNil(picture)
        XCTAssertEqual(owner.requests, [])
    }
}
