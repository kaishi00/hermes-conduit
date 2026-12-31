#if DEBUG
import AVFoundation
import SwiftUI
import UIKit

/// Studio's files on made-up media, for driving a tap on each with no Hermes
/// signed in: a film's Shelf (`-conduitStudioShelfFixture`), whose record
/// names each file's kind by its format as Studio does, and a bot's film
/// chat as the Room draws it (`-conduitStudioChatFixture`), whose files a
/// tap asks the host for and then says it couldn't open. DEBUG only.
struct StudioFilesFixtureView: View {
    static let shelfArgument = "-conduitStudioShelfFixture"
    static let chatArgument = "-conduitStudioChatFixture"

    static var isEnabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains(shelfArgument) || arguments.contains(chatArgument)
    }

    @EnvironmentObject private var appState: AppState
    @State private var chat: BackgroundChat?

    var body: some View {
        if ProcessInfo.processInfo.arguments.contains(Self.shelfArgument) {
            if let summary = StudioFilmSummary(["id": Self.filmID, "title": "Fixture film"]) {
                NavigationStack {
                    V2StudioFilmPage(client: Self.client, summary: summary, dashboard: "fixture", openChat: { _, _ in }, leave: { _ in })
                }
            }
        } else if let chat {
            V2BesideChatPane(chat: chat, inStudioRoom: true)
        } else {
            Color.clear.onAppear { chat = filmChat() }
        }
    }

    // MARK: - The Shelf

    private static let filmID = "fixturefilm1"

    /// The film as the host answers it (`GET /studio/films/{film}`).
    private static var film: [String: Any] {
        let files: [(title: String, kind: String)] = [
            ("Fixture clip", "mp4"), ("Fixture still", "png"), ("Fixture sound", "wav"), ("Fixture archive", "zip"),
        ]
        let shelf: [[String: Any]] = files.enumerated().map { index, file in
            ["id": "A-\(index)", "title": file.title, "kind": file.kind, "file": "shelf/\(index).\(file.kind)",
             "by": "Fixture", "version": 1, "approved": false, "created": 10 - index]
        }
        let previews: [String: Any] = ["shelf/0.mp4": [String: Any](), "shelf/1.png": [String: Any](),
                                       "shelf/2.wav": [String: Any]()]
        let view: [String: Any] = ["title": "Fixture film", "shelf": shelf]
        return ["id": filmID, "title": "Fixture film", "view": view, "previews": previews]
    }

    private static var client: StudioFilmsClient {
        var client = StudioFilmsClient(
            request: { _, _, _ in ["ok": true, "film": film] },
            download: { _, filename, _ in try write(still(), named: filename) }
        )
        client.stream = { _, filename in
            let isSound = filename.hasSuffix("m4a")
            return AVURLAsset(url: try write(isSound ? tone() : clip(), named: isSound ? "tone.wav" : "clip.mp4"))
        }
        return client
    }

    /// Emptied once per launch, so runs on one simulator don't pile up.
    private static let mediaFolder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StudioFilesFixture", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        return folder
    }()

    private static func write(_ data: Data, named name: String) throws -> URL {
        let folder = mediaFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try data.write(to: file)
        return file
    }

    private static func still() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 320, height: 180)).jpegData(withCompressionQuality: 0.8) { context in
            UIColor(red: 0.85, green: 0.62, blue: 0.30, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        }
    }

    /// Two quiet seconds of a 440 Hz tone, as a WAV.
    private static func tone() -> Data {
        let rate = 8_000
        let samples = (0..<(rate * 2)).map { Int16(3_000 * sin(2 * .pi * 440 * Double($0) / Double(rate))) }
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        put(UInt32(36 + samples.count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        put(UInt32(samples.count * 2))
        for sample in samples { put(sample) }
        return data
    }

    /// Two seconds of plain blue, H.264 in an MP4.
    private static func clip() -> Data {
        Data(base64Encoded: clipBase64, options: .ignoreUnknownCharacters) ?? Data()
    }

    // MARK: - The film chat

    @MainActor
    private func filmChat() -> BackgroundChat {
        let state = ChatState()
        state.messages = [
            ChatMessage(id: "u1", role: .user, content: "Use this brief.", timestamp: "2026-12-24T09:00:00Z",
                        attachments: [Attachment(id: "f1", name: "brief.pdf", uri: "/fixture/brief.pdf",
                                                 mimeType: "application/pdf", kind: .document)]),
            ChatMessage(id: "a1", role: .assistant, content: "The take:\n\nMEDIA:/fixture/take.mp4\n\nThat is all.",
                        timestamp: "2026-12-24T09:01:00Z"),
        ]
        return BackgroundChat(sessionIDs: ["fixture-film-chat"], durableSessionID: "fixture-film-chat",
                              title: "Fixture film · Studio", dashboardID: appState.dashboardIDOnScreen ?? UUID(),
                              profile: appState.activeProfile, isBotChat: false, state: state)
    }

    private static let clipBase64 = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAANobW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAB9AAAQAAAQAAAAAAAAAAAAAAAAEAAAAA
        AAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAArd0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAAB
        AAAAAAAAB9AAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAAAkAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAA
        AAEAAAfQAAAQAAABAAAAAAIvbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAAAoAAAAUABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRl
        b0hhbmRsZXIAAAAB2m1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAZpzdGJsAAAAwnN0c2QA
        AAAAAAAAAQAAALJhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAJABIAAAASAAAAAAAAAABDExhdmMgbGlieDI2NAAAAAAAAAAAAAAAAAAAAAAAAAAA
        GP//AAAAOGF2Y0MBZAAK/+EAGmdkAAqscgREf58BEAAAAwAQAAADAKDxIlhGAQAHaOhDgTSyLP34+AAAAAAQcGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAAAN
        KAAADSgAAAAYc3R0cwAAAAAAAAABAAAACgAACAAAAAAUc3RzcwAAAAAAAAABAAAAAQAAADhjdHRzAAAAAAAAAAUAAAABAAAQAAAAAAEAAFAAAAAAAQAAIAAA
        AAADAAAAAAAAAAQAAAgAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAAKAAAAAQAAADxzdHN6AAAAAAAAAAAAAAAKAAAC1QAAAA0AAAANAAAADQAAAA0AAAANAAAA
        DQAAAA0AAAANAAAADQAAABRzdGNvAAAAAAAAAAEAAAOYAAAAPXVkdGEAAAA1bWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAI
        aWxzdAAAAAhmcmVlAAADUm1kYXQAAAKvBgX//6vcRem95tlIt5Ys2CDZI+7veDI2NCAtIGNvcmUgMTY0IHIzMTA4IDMxZTE5ZjkgLSBILjI2NC9NUEVHLTQg
        QVZDIGNvZGVjIC0gQ29weWxlZnQgMjAwMy0yMDIzIC0gaHR0cDovL3d3dy52aWRlb2xhbi5vcmcveDI2NC5odG1sIC0gb3B0aW9uczogY2FiYWM9MSByZWY9
        MTYgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDEzMyBtZT11bWggc3VibWU9MTAgcHN5PTEgcHN5X3JkPTEuMDA6MC4wMCBtaXhlZF9yZWY9MSBtZV9y
        YW5nZT0yNCBjaHJvbWFfbWU9MSB0cmVsbGlzPTIgOHg4ZGN0PTEgY3FtPTAgZGVhZHpvbmU9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9
        LTIgdGhyZWFkcz0xIGxvb2thaGVhZF90aHJlYWRzPTEgc2xpY2VkX3RocmVhZHM9MCBucj0wIGRlY2ltYXRlPTEgaW50ZXJsYWNlZD0wIGJsdXJheV9jb21w
        YXQ9MCBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9OCBiX3B5cmFtaWQ9MiBiX2FkYXB0PTIgYl9iaWFzPTAgZGlyZWN0PTMgd2VpZ2h0Yj0xIG9wZW5f
        Z29wPTAgd2VpZ2h0cD0yIGtleWludD0yNTAga2V5aW50X21pbj01IHNjZW5lY3V0PTQwIGludHJhX3JlZnJlc2g9MCByY19sb29rYWhlYWQ9NjAgcmM9Y3Jm
        IG1idHJlZT0xIGNyZj00NS4wIHFjb21wPTAuNjAgcXBtaW49MCBxcG1heD02OSBxcHN0ZXA9NCBpcF9yYXRpbz0xLjQwIGFxPTE6MS4wMACAAAAAHmWIgQAC
        f/2HmjmVaFSdNXiXWX0bdpjpHIk6+f6lgQAAAAlBmgktiH//DrgAAAAJQZ4QhxBL/1lBAAAACQGeGCaIf/9kQAAAAAkBnhhGiH//ZEEAAAAJAZ4YZoh//2RB
        AAAACQGeGK1If/9kQQAAAAkBnhjNSH//ZEEAAAAJAZ4Y7Uh//2RAAAAACQGeGQ1If/9kQA==
        """
}
#endif
