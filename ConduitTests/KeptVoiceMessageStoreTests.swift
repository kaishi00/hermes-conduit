//
//  KeptVoiceMessageStoreTests.swift
//  ConduitTests
//
//  Voice messages kept until sent (issue 4223): a description beside each
//  recording, listed only with its audio, and pruned when past two weeks or
//  when a recording never stopped; a dashboard's go at its sign-out.
//

import XCTest
@testable import Conduit

final class KeptVoiceMessageStoreTests: XCTestCase {
    private var store: KeptVoiceMessageStore!

    override func setUp() {
        super.setUp()
        store = KeptVoiceMessageStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("KeptVoiceMessages-\(UUID().uuidString)", isDirectory: true)
        )
        _ = store.prepareDirectory()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: store.directory)
        super.tearDown()
    }

    private func message(_ name: String, dashboard: UUID? = nil, recordedAt: Date = Date()) -> KeptVoiceMessage {
        KeptVoiceMessage(
            fileName: name, dashboard: dashboard, profile: "default", sessionID: "chat",
            duration: 3, transcript: "hello", wordsSettled: true, sendStarted: false, recordedAt: recordedAt
        )
    }

    private func writeAudio(_ name: String, modified: Date? = nil) throws -> URL {
        let url = store.audioURL(name)
        try Data([1, 2, 3]).write(to: url)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        return url
    }

    func testAMessageIsListedOnlyWithItsAudioAndGoesWhenRemoved() throws {
        store.save(message("a.m4a"))
        XCTAssertTrue(store.messages().isEmpty, "no audio, not listed")
        let url = try writeAudio("a.m4a")
        XCTAssertEqual(store.messages().map(\.fileName), ["a.m4a"])
        XCTAssertEqual(store.message(for: url)?.transcript, "hello")

        store.remove(audioAt: url)
        XCTAssertTrue(store.messages().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAFileOutsideTheFolderIsNeverTakenForAKeptMessage() throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("a.m4a")
        store.save(message("a.m4a"))
        _ = try writeAudio("a.m4a")
        XCTAssertNil(store.message(for: outside))
    }

    func testPruneDropsOldMessagesAndRecordingsThatNeverStopped() throws {
        let now = Date()
        store.save(message("old.m4a", recordedAt: now.addingTimeInterval(-KeptVoiceMessageStore.maximumAge - 60)))
        _ = try writeAudio("old.m4a")
        store.save(message("new.m4a", recordedAt: now))
        _ = try writeAudio("new.m4a")
        let stale = try writeAudio("unstopped.m4a", modified: now.addingTimeInterval(-KeptVoiceMessageStore.orphanAge - 60))
        let recording = try writeAudio("recording.m4a", modified: now.addingTimeInterval(-KeptVoiceMessageStore.orphanAge - 60))
        let fresh = try writeAudio("fresh.m4a", modified: now)
        store.save(message("gone.m4a"))

        store.prune(now: now, recording: recording)

        XCTAssertEqual(store.messages().map(\.fileName), ["new.m4a"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "a recording Conduit ended before it stopped")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.path), "the one recording now stays")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "one that may still be recording stays")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("gone.m4a.json").path))
    }

    func testASignOutForgetsOnlyThatDashboardsMessages() throws {
        let signedOut = UUID()
        let other = UUID()
        store.save(message("mine.m4a", dashboard: signedOut))
        let mine = try writeAudio("mine.m4a")
        store.save(message("theirs.m4a", dashboard: other))
        _ = try writeAudio("theirs.m4a")
        store.save(message("unsaved.m4a"))
        _ = try writeAudio("unsaved.m4a")

        store.removeMessages(ofDashboard: signedOut)
        XCTAssertEqual(Set(store.messages().map(\.fileName)), ["theirs.m4a", "unsaved.m4a"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: mine.path), "its audio goes too")

        store.removeMessages(ofDashboard: nil)
        XCTAssertEqual(store.messages().map(\.fileName), ["theirs.m4a"])
    }

    func testANewRecordingNeverTakesAKeptOnesName() throws {
        let second = Date(timeIntervalSince1970: 1_000_000)
        let first = VoiceMessageRecorder.newFileURL(in: store.directory, at: second)
        try Data([1, 2, 3]).write(to: first)

        let next = VoiceMessageRecorder.newFileURL(in: store.directory, at: second)
        XCTAssertNotEqual(next, first, "the same second (or a clock set back) gets its own name")
        XCTAssertEqual(next.deletingPathExtension().lastPathComponent, first.deletingPathExtension().lastPathComponent + "-2")
        XCTAssertEqual(next.pathExtension, "m4a")
        XCTAssertEqual(try Data(contentsOf: first), Data([1, 2, 3]), "the kept one is untouched")
    }
}
