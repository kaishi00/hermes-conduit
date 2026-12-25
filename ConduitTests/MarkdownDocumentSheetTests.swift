//
//  MarkdownDocumentSheetTests.swift
//  ConduitTests
//
//  The decisions a Markdown artifact makes before its sheet is drawn: which
//  names are Markdown, how the host's text is decoded, and the file name the
//  Open/Share handoff uses on a Windows or a Mac host, and the presenter
//  refusing to share or save a staged copy that's gone (issues 2701, 1809).
//

import XCTest
@testable import Conduit

/// Counts the host reads a load makes.
private actor MarkdownLoadProbe {
    private(set) var calls = 0
    let response: String?

    init(response: String?) { self.response = response }

    func fetch() -> String? {
        calls += 1
        return response
    }
}

final class MarkdownDocumentSheetTests: XCTestCase {
    func testMarkdownNamesFromWindowsAndMacPaths() {
        XCTAssertTrue(MarkdownArtifact.isMarkdown("C:\\Hermes\\work\\PLAN.md"))
        XCTAssertTrue(MarkdownArtifact.isMarkdown("G:\\Hermes\\documents\\card.markdown"))
        XCTAssertTrue(MarkdownArtifact.isMarkdown("/Users/chencha/Hermes/notes.mdown"))
        XCTAssertTrue(MarkdownArtifact.isMarkdown("REPORT.MD"))
        XCTAssertTrue(MarkdownArtifact.isMarkdown("PLAN.md?download=1"))
        XCTAssertFalse(MarkdownArtifact.isMarkdown("C:\\Hermes\\work\\PLAN.txt"))
        XCTAssertFalse(MarkdownArtifact.isMarkdown("README"))
    }

    func testDecodedTextIsTheFileAndBinaryIsRefused() {
        let source = "# Plan\n\n| host | state |\n|---|---|\n| Mac | ready |\n"
        let dataURL = "data:text/markdown;base64," + Data(source.utf8).base64EncodedString()
        XCTAssertEqual(MarkdownArtifact.text(from: dataURL), source)

        let binary = Data([0xFF, 0xFE, 0xFD]).base64EncodedString()
        XCTAssertNil(MarkdownArtifact.text(from: "data:application/octet-stream;base64,\(binary)"))
        XCTAssertNil(MarkdownArtifact.text(from: "data:text/markdown;base64,"))
        XCTAssertNil(MarkdownArtifact.text(from: dataURL, maxBytes: 4))
    }

    func testConfigurationPathsAreHiddenUntilRevealed() {
        XCTAssertTrue(WorkspaceDocumentPolicy.isConfiguration("/project/config.YAML"))
        XCTAssertTrue(WorkspaceDocumentPolicy.isConfiguration(#"C:\project\settings.toml"#))
        XCTAssertTrue(WorkspaceDocumentPolicy.isEnvironmentFile("/project/.ENV.production"))
        XCTAssertTrue(WorkspaceDocumentPolicy.isEnvironmentFile("/project/.envrc"))
        XCTAssertTrue(WorkspaceDocumentPolicy.isEnvironmentFile("/project/notes.txt", resolvedPath: "/project/.env"))
        XCTAssertTrue(WorkspaceDocumentPolicy.isEnvironmentFile("/project/.envrc", resolvedPath: "/project/notes.txt"))
        XCTAssertTrue(WorkspacePathLinks.isPathShaped(".env", needsFolder: false))
        XCTAssertFalse(WorkspaceDocumentPolicy.isEnvironmentFile("/project/env.swift"))
        XCTAssertFalse(WorkspaceDocumentPolicy.isConfiguration("/project/notes.md"))
        XCTAssertTrue(WorkspaceDocumentPolicy.isConfiguration("/project/notes.txt", resolvedPath: "/project/config.toml"))
        XCTAssertTrue(WorkspaceDocumentPolicy.isConfiguration("/project/config.toml", resolvedPath: "/project/notes.txt"))
        XCTAssertFalse(WorkspaceDocumentPolicy.isConfiguration("/project/notes.txt", resolvedPath: "/project/notes.md"))
    }

    func testRoomUploadsAndEnvironmentFilesAreIneligibleForWorkspaceEditing() {
        XCTAssertFalse(WorkspaceDocumentPolicy.canEditOriginal(at: "/home/bot/.hermes/conduit/room-files/upload/notes.md"))
        XCTAssertFalse(WorkspaceDocumentPolicy.canEditOriginal(at: "/conduit-room-attachments/room/file/notes.md"))
        XCTAssertFalse(WorkspaceDocumentPolicy.canEditOriginal(at: "/home/bot/.hermes/conduit/room-files/upload/./notes.md"))
        XCTAssertFalse(WorkspaceDocumentPolicy.canEditOriginal(at: "~/conduit/room-files/upload//notes.md"))
        XCTAssertFalse(WorkspaceDocumentPolicy.canEditOriginal(at: #"C:\hermes\conduit\room-files\upload\.\notes.md"#))
        XCTAssertFalse(WorkspaceDocumentPolicy.canEditOriginal(at: "C:/hermes/Conduit/ROOM-FILES/upload/notes.md"))
        XCTAssertTrue(WorkspaceDocumentPolicy.canEditOriginal(at: #"C:\project\notes.md"#))
        XCTAssertFalse(WorkspaceDocumentPolicy.matchesEditableTarget("/elsewhere/notes.md", expected: "/project/notes.md"))
        XCTAssertTrue(WorkspaceDocumentPolicy.matchesEditableTarget("/project/notes.md", expected: "/project/notes.md"))
        XCTAssertFalse(WorkspaceDocumentPolicy.canEditOriginal(at: "/project/.env"))
        XCTAssertTrue(WorkspaceDocumentPolicy.canEditOriginal(at: "/project/notes.md"))
    }

    func testConfigDraftKeepsItsOldVersionWhenAHostAcknowledgesWithoutADate() {
        let readAt = Date(timeIntervalSince1970: 123)
        let savedAt = Date(timeIntervalSince1970: 456)
        XCTAssertEqual(WorkspaceDocumentPolicy.versionAfterSave(path: "/project/settings.toml",
                                                               readAt: readAt, savedAt: nil), readAt)
        XCTAssertNil(WorkspaceDocumentPolicy.versionAfterSave(path: "/project/notes.md",
                                                              readAt: readAt, savedAt: nil))
        XCTAssertEqual(WorkspaceDocumentPolicy.versionAfterSave(path: "/project/notes.txt", resolvedPath: "/project/settings.toml",
                                                               readAt: readAt, savedAt: nil), readAt)
        XCTAssertEqual(WorkspaceDocumentPolicy.versionAfterSave(path: "/project/settings.toml",
                                                               readAt: readAt, savedAt: savedAt), savedAt)
    }

    func testPreviewCanEditOnlyTheListedOriginalWithAVersion() {
        let path = "/project/settings.toml"
        let modified = Date(timeIntervalSince1970: 123)
        var entry = WorkspaceEntry(name: "settings.toml", path: path, isDirectory: false, modified: modified)
        var listing = WorkspaceListing(path: "/project", entries: [entry], truncated: false)
        XCTAssertEqual(WorkspaceDocumentPolicy.editVersion(path: path, root: "/project", listing: listing), modified)
        XCTAssertEqual(WorkspaceDocumentPolicy.editVersion(path: "~/settings.toml", root: "~", listing: listing), modified)
        XCTAssertNil(WorkspaceDocumentPolicy.editVersion(path: "/elsewhere/settings.toml", root: "/project", listing: listing))
        entry.isDirectory = true
        listing.entries = [entry]
        XCTAssertNil(WorkspaceDocumentPolicy.editVersion(path: path, root: "/project", listing: listing))
        entry.isDirectory = false
        entry.modified = nil
        listing.entries = [entry]
        XCTAssertNil(WorkspaceDocumentPolicy.editVersion(path: path, root: "/project", listing: listing))
    }

    @MainActor
    func testPreviewEditorReadsTheVersionBeforeTextAndSavesTheOriginalPath() async throws {
        let root = "/project"
        let path = "/project/settings.toml"
        let entry: [String: Any] = ["name": "settings.toml", "path": path, "isDirectory": false, "mtime": 123]
        var operations: [String] = []
        let client = WorkspaceFilesClient(profile: "default", explicitProfile: true, request: { route, method, body in
            if method == "GET" {
                XCTAssertTrue(route.contains("/workspace/list"))
                XCTAssertTrue(route.contains("profile=default"))
                operations.append("list")
                return ["ok": true, "entries": [entry]]
            }
            XCTAssertTrue(route.contains("/workspace/save"))
            XCTAssertTrue(route.contains("profile=default"))
            XCTAssertEqual(body?["root"] as? String, root)
            XCTAssertEqual(body?["path"] as? String, path)
            XCTAssertEqual(body?["expected_mtime"] as? Double, 123)
            XCTAssertEqual(body?["content"] as? String, "enabled = true")
            operations.append("write")
            return ["ok": true, "entry": entry]
        })
        let editor = WorkspaceDocumentEditing(path: path, root: root, client: client, resolvePath: { path }, dataURL: {
            operations.append("read")
            return "data:text/plain;base64," + Data("enabled = false".utf8).base64EncodedString()
        }, didSave: { operations.append("saved") })

        let loaded = try await editor.open()
        var draft = try XCTUnwrap(loaded)
        draft.text = "enabled = true"
        try await editor.save(draft)

        XCTAssertEqual(operations, ["list", "read", "write", "saved"])
    }

    @MainActor
    func testPreviewEditorRetriesAConflictOnlyAfterExplicitReplacement() async throws {
        var versions: [Double?] = []
        var saved = false
        let path = "/project/notes.md"
        let client = WorkspaceFilesClient(profile: "work", request: { _, _, body in
            XCTAssertEqual(body?["path"] as? String, path)
            XCTAssertEqual(body?["content"] as? String, "my draft")
            versions.append(body?["expected_mtime"] as? Double)
            if versions.count == 1 { throw DashboardTicketBridgeError.http(status: 409, detail: "File changed") }
            return ["ok": true]
        })
        let editor = WorkspaceDocumentEditing(path: path, root: "/project", client: client, resolvePath: { path }, dataURL: { nil },
                                              didSave: { saved = true })
        let draft = WorkspaceDocumentEditing.Draft(original: "before", version: Date(timeIntervalSince1970: 123),
                                                   resolvedPath: path, text: "my draft")

        var sent = false
        do {
            try await editor.save(draft) { sent = true }
            XCTFail("The initial save must report the host's conflict")
        } catch DashboardTicketBridgeError.http(status: 409, _) {
            XCTAssertEqual(versions, [123])
            XCTAssertFalse(saved)
            XCTAssertTrue(sent)
        }

        // A lookup that fails before it leaves nothing on the host (issue 5372).
        let offline = WorkspaceDocumentEditing(path: path, root: "/project", client: client, resolvePath: { throw URLError(.timedOut) },
                                               dataURL: { nil }, didSave: {})
        sent = false
        do {
            try await offline.save(draft) { sent = true }
            XCTFail("The lookup's failure must be reported")
        } catch {
            XCTAssertFalse(sent)
        }

        try await editor.save(draft, replacingChangedFile: true)
        XCTAssertEqual(versions, [123, nil])
        XCTAssertTrue(saved)
    }

    /// Issue 4074: a host that takes a save without saying the file's date
    /// is asked for it, and the date counts only while the file still holds
    /// what was saved. Otherwise the draft keeps its old version, and the
    /// next save asks before replacing someone else's edit.
    @MainActor
    func testADatelessSaveRecoversItsVersionOnlyWhileTheHostHoldsTheSavedText() async throws {
        let path = "/project/settings.toml"
        let entry: [String: Any] = ["name": "settings.toml", "path": path, "isDirectory": false, "mtime": 456]
        var operations: [String] = []
        var onHost = "enabled = true"
        let client = WorkspaceFilesClient(profile: "work", request: { _, method, _ in
            XCTAssertEqual(method, "GET")
            operations.append("list")
            return ["ok": true, "entries": [entry]]
        })
        let editor = WorkspaceDocumentEditing(path: path, root: "/project", client: client, resolvePath: { path }, dataURL: {
            operations.append("read")
            return "data:text/plain;base64," + Data(onHost.utf8).base64EncodedString()
        }, didSave: {})

        let recovered = await editor.versionOnHost(holding: "enabled = true")
        XCTAssertEqual(recovered, Date(timeIntervalSince1970: 456))
        XCTAssertEqual(operations, ["list", "read"], "the date is read before the text, as when the editor opens")

        // The same read says what a save that timed out left there (issue 5372).
        let now = await editor.onHost()
        XCTAssertEqual(now?.text, "enabled = true")
        XCTAssertEqual(now?.version, Date(timeIntervalSince1970: 456))

        onHost = "enabled = false # someone else"
        let changed = await editor.versionOnHost(holding: "enabled = true")
        XCTAssertNil(changed, "another edit landed: the old version stays, and the next save asks")

        XCTAssertNil(WorkspaceDocumentPolicy.versionAfterDatelessSave(listed: Date(timeIntervalSince1970: 456),
                                                                      textNow: nil, saved: "enabled = true"))
    }

    @MainActor
    func testPreviewEditorRefusesAnAliasToAStoredRoomUpload() async throws {
        let alias = "/project/notes.md"
        let upload = "/home/bot/.hermes/conduit/room-files/upload/notes.md"
        let client = WorkspaceFilesClient(profile: "work", request: { _, method, _ in
            XCTAssertEqual(method, "GET")
            let entry: [String: Any] = ["name": "notes.md", "path": alias, "isDirectory": false, "mtime": 123]
            return ["ok": true, "entries": [entry]]
        })
        var resolvedPath = upload
        var reads = 0
        let editor = WorkspaceDocumentEditing(path: alias, root: "/project", client: client,
                                              resolvePath: { resolvedPath }, dataURL: {
            reads += 1
            return "data:text/plain;base64," + Data("original".utf8).base64EncodedString()
        }, didSave: { XCTFail("A room upload must stay read-only") })

        let refused = try await editor.open()
        XCTAssertNil(refused)
        XCTAssertEqual(reads, 0)

        resolvedPath = alias
        let opened = try await editor.open()
        var draft = try XCTUnwrap(opened)
        draft.text = "my draft"
        resolvedPath = upload
        do {
            try await editor.save(draft, replacingChangedFile: true)
            XCTFail("Replacement must refuse a link that now resolves to a stored upload")
        } catch DashboardTicketBridgeError.requestFailed(_) {
            XCTAssertEqual(reads, 1)
        }
    }

    func testEditableDocumentDecodesCompleteUTF8IncludingAnEmptyFile() {
        let text = "configured = true\r\n"
        let encoded = Data(text.utf8).base64EncodedString()
        XCTAssertEqual(MarkdownArtifact.completeText(from: "data:text/plain;base64,\(encoded)"), text)
        XCTAssertEqual(MarkdownArtifact.completeText(from: "data:text/plain;base64,"), "")
        let withBOM = Data([0xEF, 0xBB, 0xBF, 0x61])
        let decoded = MarkdownArtifact.completeText(from: "data:text/plain;base64," + withBOM.base64EncodedString())
        XCTAssertEqual(decoded.map { Data($0.utf8) }, withBOM)
        XCTAssertNil(MarkdownArtifact.completeText(from: "data:text/plain;base64,AP8="))
        XCTAssertNil(MarkdownArtifact.completeText(from: "data:text/plain;base64,\(encoded)", maxBytes: 2))
    }

    func testHandoffNameKeepsTheLastComponentOnBothHosts() {
        XCTAssertEqual(MediaPreviewPresenter.sanitizedFilename("C:\\Hermes\\work\\PLAN.md"), "PLAN.md")
        XCTAssertEqual(MediaPreviewPresenter.sanitizedFilename("/Users/chencha/Hermes/PLAN.md"), "PLAN.md")
        XCTAssertEqual(MediaPreviewPresenter.sanitizedFilename("PLAN.md?download=1"), "PLAN.md")
    }

    func testHandoffKeepsAMarkdownNameWhenTheCardsLabelHasNone() {
        XCTAssertEqual(MarkdownArtifact.handoffName(title: "Report", path: "/tmp/out/PLAN.md"), "PLAN.md")
        XCTAssertEqual(MarkdownArtifact.handoffName(title: "Report", path: "C:\\Hermes\\PLAN.md"), "PLAN.md")
        XCTAssertEqual(MarkdownArtifact.handoffName(title: "notes.md", path: "/tmp/x/other.md"), "notes.md")
    }

    func testLoadSkipsAFileKnownToBeOverTheCeiling() async {
        // The host would answer, so a nil says the reader never asked: the
        // fallback downloads the file once instead.
        let dataURL = "data:text/markdown;base64," + Data("# Big".utf8).base64EncodedString()
        let probe = MarkdownLoadProbe(response: dataURL)
        let text = await MarkdownArtifact.load(
            path: "/tmp/BIG.md", knownSize: Int64(DataURLLimits.maxDecodedBytes) + 1,
            dataURL: { _ in await probe.fetch() }
        )
        XCTAssertNil(text)
        let calls = await probe.calls
        XCTAssertEqual(calls, 0)
    }

    func testLoadReadsTheTextAndFallsBackWhenTheHostHasNone() async {
        let source = "# Notes\n\n- [x] done\n"
        let dataURL = "data:text/markdown;base64," + Data(source.utf8).base64EncodedString()
        let loaded = await MarkdownArtifact.load(path: "C:\\Hermes\\notes.md", dataURL: { _ in dataURL })
        XCTAssertEqual(loaded, source)
        let missing = await MarkdownArtifact.load(path: "/Users/x/gone.md", dataURL: { _ in nil })
        XCTAssertNil(missing)
    }

    /// The reader's Share and Open fall back to the presenter's share sheet
    /// (not a ShareLink, which shows nothing from a menu on iPad, issue
    /// 2701). A staged copy that's gone is a refusal the sheet turns into
    /// an alert, never a quiet no-op.
    @MainActor
    func testShareOfAStagedCopyThatIsGoneIsRefused() {
        let gone = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("notes.md")
        XCTAssertFalse(MediaPreviewPresenter.shared.presentShare(fileURL: gone))
    }

    /// Save to Files (issue 1809) refuses a file that's gone and still
    /// removes the copy staged for it, so a failed save leaves nothing.
    @MainActor
    func testSaveToFilesOfAFileThatIsGoneIsRefusedAndItsFolderRemoved() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let gone = directory.appendingPathComponent("report.xlsx")
        XCTAssertFalse(MediaPreviewPresenter.shared.presentSaveToFiles(fileURL: gone, ownedDirectory: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        // The reader's Save hands over a copy of its file; a file that's
        // gone has nothing to copy.
        let copied = await MediaPreviewPresenter.shared.presentSaveToFiles(copyOf: gone)
        XCTAssertFalse(copied)
    }
}
