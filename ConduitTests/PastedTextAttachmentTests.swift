//
//  PastedTextAttachmentTests.swift
//  ConduitTests
//
//  A long paste becomes a text attachment (PastedText): Hermes Desktop's
//  threshold and file name, so both apps read it as pasted content, and
//  its text survives an edit and going back into the message.
//

import XCTest
@testable import Conduit

extension ComposerAttachmentPolicyTests {
    func testOnlyPastesPastDesktopsThresholdBecomeAttachments() {
        XCTAssertFalse(PastedText.becomesAttachment(String(repeating: "a", count: 3_000)))
        XCTAssertTrue(PastedText.becomesAttachment(String(repeating: "a", count: 3_001)))
        XCTAssertFalse(PastedText.becomesAttachment(""))
    }

    func testAPasteIsNamedAsDesktopNamesIt() {
        let date = Date(timeIntervalSince1970: 1_793_300_000.25)
        let name = PastedText.filename(now: date)
        XCTAssertTrue(name.hasPrefix("pasted_content_"), name)
        XCTAssertTrue(name.hasSuffix(".txt"), name)
        XCTAssertNotNil(name.wholeMatch(of: #/pasted_content_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}-\d{3}_[0-9a-f]{6}\.txt/#), name)
        XCTAssertTrue(PastedText.isPastedText(name))
    }

    func testPastesAreKnownByNameWhereverHermesStoredThem() {
        XCTAssertTrue(PastedText.isPastedText("pasted_content_2026-10-29_20-50-06-123_a1b2c3.txt"))
        XCTAssertTrue(PastedText.isPastedText("attachments/pasted_content_2026-10-29_20-50-06-123_a1b2c3-2.txt"))
        XCTAssertFalse(PastedText.isPastedText("notes.txt"))
        XCTAssertFalse(PastedText.isPastedText("pasted_content_2026.pdf"))
        // Only Desktop's generated shape: a file the user named like it isn't one.
        XCTAssertFalse(PastedText.isPastedText("pasted_content_notes.txt"))

        let file = Attachment(id: "a", name: "pasted_content_2026-10-29_20-50-06-123_a1b2c3.txt", uri: "/tmp/x", mimeType: "text/plain", kind: .document)
        XCTAssertEqual(AttachmentTypePolicy.displayName(for: file), PastedText.displayName)
        XCTAssertEqual(AttachmentTypePolicy.symbolName(for: file), "doc.plaintext")
        let other = Attachment(id: "b", name: "report.pdf", uri: "/tmp/r", mimeType: "application/pdf", kind: .document)
        XCTAssertEqual(AttachmentTypePolicy.displayName(for: other), "report.pdf")
    }

    func testAPasteIsStagedAsTextAndKeepsItsIdWhenEdited() throws {
        let pasted = String(repeating: "line of a log\n", count: 400)
        guard case .staged(let attachment) = PastedText.stage(pasted, limitMegabytes: 16) else {
            return XCTFail("the paste wasn't staged")
        }
        defer { ComposerBar.discardStagedFile(attachment) }
        XCTAssertEqual(attachment.kind, .document)
        XCTAssertEqual(attachment.mimeType, "text/plain")
        XCTAssertTrue(PastedText.isPastedText(attachment))
        XCTAssertEqual(PastedText.text(of: attachment), pasted)

        guard case .staged(let edited) = PastedText.restage(attachment, with: "shorter", limitMegabytes: 16) else {
            return XCTFail("the edit wasn't staged")
        }
        defer { ComposerBar.discardStagedFile(edited) }
        XCTAssertEqual(edited.id, attachment.id)
        XCTAssertEqual(edited.name, attachment.name)
        XCTAssertNotEqual(edited.uri, attachment.uri)
        XCTAssertEqual(PastedText.text(of: edited), "shorter")
    }

    func testAPasteOverTheLimitIsNamedAsPastedText() {
        let pasted = String(repeating: "x", count: 1024 * 1024 + 1)
        guard case .tooLarge(let name) = PastedText.stage(pasted, limitMegabytes: 1) else {
            return XCTFail("a paste over the limit was staged")
        }
        XCTAssertEqual(name, PastedText.displayName)
    }

    func testAPastePutBackGoesAfterWhatWasTyped() {
        XCTAssertEqual(PastedText.joined("", with: "log"), "log")
        XCTAssertEqual(PastedText.joined("  \n", with: "log"), "log")
        XCTAssertEqual(PastedText.joined("Why does this fail?", with: "log"), "Why does this fail?\n\nlog")
        XCTAssertEqual(PastedText.joined("Why?\n", with: "log"), "Why?\n\nlog")
        XCTAssertEqual(PastedText.joined("Why?", with: ""), "Why?")
    }

    func testTheChipPreviewsThePastesFirstWords() {
        XCTAssertEqual(PastedText.preview(of: "\n\n   First line  \nsecond"), "First line")
        let long = String(repeating: "w", count: 100)
        XCTAssertEqual(PastedText.preview(of: long, limit: 10), "wwwwwwwwww…")
    }
}

extension ComposerAttachmentPolicyTests {
    func testHermesTitlesAPasteFromItsFirstThousandCharacters() {
        let pasted = String(repeating: "é", count: 5_000)
        guard case .staged(let attachment) = PastedText.stage(pasted, limitMegabytes: 16) else {
            return XCTFail("the paste wasn't staged")
        }
        defer { ComposerBar.discardStagedFile(attachment) }
        let picture = Attachment(id: "p", name: "photo.jpg", uri: "file:///nowhere.jpg", mimeType: "image/jpeg", kind: .image)
        XCTAssertEqual(PastedText.titlePreview(in: [picture, attachment]), String(repeating: "é", count: 1_000))
        XCTAssertNil(PastedText.titlePreview(in: [picture]))

        guard case .staged(let padded) = PastedText.stage("\n\n  Stack trace\n" + String(repeating: "x", count: 3_000), limitMegabytes: 16) else {
            return XCTFail("the padded paste wasn't staged")
        }
        defer { ComposerBar.discardStagedFile(padded) }
        XCTAssertEqual(PastedText.titlePreview(in: [padded], limit: 20), "Stack trace\nxxxx")
    }
}

extension ComposerAttachmentPolicyTests {
    func testAPasteStaysInTheFieldWhereTheComposerCantTakeFiles() {
        XCTAssertTrue(PastedText.chatComposerTakesPaste(enabled: true, waitsForChat: false))
        // Locked, or a chat on its way whose waiting message is words only.
        XCTAssertFalse(PastedText.chatComposerTakesPaste(enabled: false, waitsForChat: false))
        XCTAssertFalse(PastedText.chatComposerTakesPaste(enabled: true, waitsForChat: true))
        XCTAssertTrue(PastedText.roomComposerTakesPaste(canStoreFiles: true, disbanded: false))
        XCTAssertFalse(PastedText.roomComposerTakesPaste(canStoreFiles: false, disbanded: false))
        XCTAssertFalse(PastedText.roomComposerTakesPaste(canStoreFiles: true, disbanded: true))
    }

    func testAPastesSizeIsCheckedBeforeItIsWritten() {
        XCTAssertTrue(PastedText.fits(String(repeating: "x", count: 1024 * 1024), limitMegabytes: 1))
        XCTAssertFalse(PastedText.fits(String(repeating: "x", count: 1024 * 1024 + 1), limitMegabytes: 1))
    }

    func testTheChipReadsOnlyTheStartOfAPaste() {
        let pasted = "\n\nFirst line\n" + String(repeating: "more\n", count: 10_000)
        guard case .staged(let attachment) = PastedText.stage(pasted, limitMegabytes: 16) else {
            return XCTFail("the paste wasn't staged")
        }
        defer { ComposerBar.discardStagedFile(attachment) }
        XCTAssertEqual(PastedText.chipPreview(of: attachment), "First line")
        XCTAssertEqual(PastedText.prefix(of: attachment, limit: 12), "\n\nFirst line")
    }

    /// Issue 5111: what a sent file's chip can read back from the host.
    func testAnEnormousPasteOpensAsAFileInstead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(PastedText.opensAsText(fileAt: url), "there's no such file")
        try Data(count: PastedText.maxReadableBytes).write(to: url)
        XCTAssertTrue(PastedText.opensAsText(fileAt: url))
        try Data(count: PastedText.maxReadableBytes + 1).write(to: URL(fileURLWithPath: url.path))
        XCTAssertFalse(PastedText.opensAsText(fileAt: URL(fileURLWithPath: url.path)))
    }

    func testASentFilesReferenceIsReadFromTheHostWhenItIsAPath() {
        XCTAssertTrue(AppState.namesHostFile("/root/.hermes/attachments/notes.txt"))
        XCTAssertTrue(AppState.namesHostFile("~/.hermes/attachments/notes.txt"))
        XCTAssertTrue(AppState.namesHostFile(".hermes/attachments/notes.txt"), "named from the chat's folder")
        XCTAssertTrue(AppState.namesHostFile("C:\\Users\\me\\notes.txt"), "a Windows host's")
        XCTAssertFalse(AppState.namesHostFile("file:///tmp/notes.txt"), "a copy on this device")
        XCTAssertTrue(AppState.namesHostFile("notes.txt"), "a file in the chat's folder (issue 5366)")
        XCTAssertFalse(AppState.namesHostFile(""), "a picture known only by its message")
        XCTAssertFalse(AppState.namesHostFile("data:text/plain;base64,YS9i"))
    }

    func testASentFileWithoutThePluginIsLookedForInTheChatsAndTheHomeFolder() {
        XCTAssertEqual(
            AppState.sentFileCandidates(".hermes/attachments/a.txt", inFolder: "/w/app/.hermes/attachments/a.txt"),
            ["/w/app/.hermes/attachments/a.txt", "~/.hermes/attachments/a.txt"]
        )
        XCTAssertEqual(
            AppState.sentFileCandidates(".hermes/attachments/a.txt", inFolder: ".hermes/attachments/a.txt"),
            ["~/.hermes/attachments/a.txt"], "a chat with no folder"
        )
        XCTAssertEqual(AppState.sentFileCandidates("docs/a.txt", inFolder: "/w/app/docs/a.txt"), ["/w/app/docs/a.txt"])
    }
}
