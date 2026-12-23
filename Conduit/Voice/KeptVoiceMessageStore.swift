//
//  KeptVoiceMessageStore.swift
//  Conduit
//
//  A voice message recorded and not yet sent, kept on this iPhone beside
//  its audio file (issue 4223). The recording used to sit in the temporary
//  folder with its words only in memory, so Conduit being stopped while
//  the words or the send were on their way (iOS reclaiming it once it was
//  locked or left, or the person closing it) lost what was said. Now a
//  stopped recording is described here as it stops, and offered again,
//  ready to send, the next time its chat is open. It is never sent on its
//  own: a message waiting to send goes back to its chat the same way
//  (#417).
//

import Foundation
import os

private let keptVoiceMessageLog = Logger(subsystem: "com.milim.relay", category: "KeptVoiceMessage")

/// One kept voice message: its `.m4a` and `<name>.json` beside it.
struct KeptVoiceMessage: Codable, Equatable, Sendable {
    /// The audio file's name in the store's folder.
    let fileName: String
    /// The chat it was recorded in, by its durable id, so a relaunch that
    /// opens the chat under another runtime id still finds it.
    let dashboard: UUID?
    let profile: String
    let sessionID: String
    let duration: TimeInterval
    /// What was said, so far as its words came before Conduit stopped.
    var transcript: String
    /// False while its last words were still on their way, or when they
    /// never came: the transcript is only part of the message.
    var wordsSettled: Bool
    /// The send had started: the message may already be in the chat.
    var sendStarted: Bool
    let recordedAt: Date
    /// `wordsSettled`, from a build that sets it only when the recognizer's
    /// last words came. Earlier builds also set it after a recognizer that
    /// failed or ran out of time, so without this key the transcript may be
    /// part of the message and its audio goes with it.
    var heardItAll: Bool?
}

/// The kept voice messages, in Application Support, out of iCloud backups.
/// The recorder writes its audio straight into this folder, so a message
/// that stops is already on disk; its description follows.
struct KeptVoiceMessageStore: Sendable {
    /// Unsent messages go after two weeks, as kept dictation does.
    static let maximumAge: TimeInterval = 14 * 24 * 60 * 60
    /// An audio file with no description is a recording that never stopped
    /// (Conduit ended mid-recording, so the file can't be played): removed
    /// once it is this old, never while it may still be recording.
    static let orphanAge: TimeInterval = 20 * 60
    static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    static let shared = KeptVoiceMessageStore()

    let directory: URL

    init(directory: URL = Self.defaultDirectory()) {
        self.directory = directory
    }

    static func defaultDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("VoiceMessages", isDirectory: true)
    }

    /// The folder, made and kept out of backups, for a new recording.
    func prepareDirectory() -> URL {
        let fileManager = FileManager.default
        let attributes: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
        ]
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        try? fileManager.setAttributes(attributes, ofItemAtPath: directory.path)
        var directoryURL = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directoryURL.setResourceValues(values)
        return directory
    }

    /// Writes (or rewrites) a message's description.
    /// A failed write is logged: the message still sends from its preview,
    /// but isn't kept if Conduit stops first (and its audio goes with the
    /// next launch's pruning).
    func save(_ message: KeptVoiceMessage) {
        do {
            let data = try JSONEncoder().encode(message)
            try data.write(to: metadataURL(message.fileName), options: Self.writeOptions)
        } catch {
            keptVoiceMessageLog.error("Couldn't keep a voice message's description: \(LogRedaction.describing(error), privacy: .public)")
        }
    }

    /// The message whose audio is `url`, if it is kept.
    func message(for url: URL) -> KeptVoiceMessage? {
        guard url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else { return nil }
        return read(metadataURL(url.lastPathComponent))
    }

    /// Every message whose audio and description are both there, newest first.
    func messages() -> [KeptVoiceMessage] {
        let fileManager = FileManager.default
        return files(withExtension: "json").compactMap { url -> KeptVoiceMessage? in
            guard let message = read(url), fileManager.fileExists(atPath: audioURL(message.fileName).path) else { return nil }
            return message
        }
        .sorted { $0.recordedAt > $1.recordedAt }
    }

    func audioURL(_ fileName: String) -> URL {
        directory.appendingPathComponent(fileName)
    }

    /// Forgets the message whose audio is `url`: its description, and the
    /// audio too when `audio` is set.
    func remove(audioAt url: URL, audio: Bool = true) {
        guard url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else {
            if audio { try? FileManager.default.removeItem(at: url) }
            return
        }
        try? FileManager.default.removeItem(at: metadataURL(url.lastPathComponent))
        if audio { try? FileManager.default.removeItem(at: url) }
    }

    /// Forgets every message kept for `dashboard` (nil: one recorded on a
    /// server not yet saved), at its sign-out or move to another server:
    /// what was said belongs to the signed-out user, as its drafts do.
    func removeMessages(ofDashboard dashboard: UUID?) {
        for message in messages() where message.dashboard == dashboard {
            remove(audioAt: audioURL(message.fileName))
        }
    }

    /// Removes messages past `maximumAge`, descriptions without audio, and
    /// audio without a description past `orphanAge` except `recording`, the
    /// file the recorder is writing now.
    func prune(now: Date = Date(), recording: URL? = nil) {
        let fileManager = FileManager.default
        for message in messages() where now.timeIntervalSince(message.recordedAt) > Self.maximumAge {
            remove(audioAt: audioURL(message.fileName))
        }
        for url in files(withExtension: "json") where !fileManager.fileExists(atPath: audioURL(url.deletingPathExtension().lastPathComponent).path) {
            try? fileManager.removeItem(at: url)
        }
        for url in files(withExtension: "m4a") {
            guard url.standardizedFileURL != recording?.standardizedFileURL,
                  !fileManager.fileExists(atPath: metadataURL(url.lastPathComponent).path) else { continue }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > Self.orphanAge {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    private func read(_ url: URL) -> KeptVoiceMessage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(KeptVoiceMessage.self, from: data)
    }

    /// `<name>.m4a.json`, beside the audio.
    private func metadataURL(_ fileName: String) -> URL {
        directory.appendingPathComponent(fileName).appendingPathExtension("json")
    }

    private func files(withExtension pathExtension: String) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return urls.filter { $0.pathExtension == pathExtension }
    }
}
