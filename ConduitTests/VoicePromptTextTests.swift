import XCTest
@testable import Conduit

/// What a live call adds to a request for Hermes never shows as the user's
/// words (a Thai user's screenshot, 2026-12-29).
@MainActor
final class VoicePromptTextTests: XCTestCase {
    private let recent = WatchBridgeDelegation.contextMarker
    private let theirs = VoiceRequestWords.marker
    private let next = "[The next request from the same Conduit voice conversation. As before, end your final message with a plain-language summary that can be read aloud.]\n\n"
    private let lines = "User (handled separately): อืม ตอบไปแล้ว\nAssistant: รับครับ\n\nอีกย่อหน้า\nUser: แคปเฉพาะแอปนี้นะ"

    private func sideChat(_ title: String = "Trip [2027]") -> String {
        VoiceBackgroundJobSupervisor.sideChatContextBlock("User: hi\nAssistant: Hello.", title: title)
    }

    private func row(_ text: String, id: Double = 7) -> ChatMessage {
        MessageNormalizer.normalizeMessages([
            .object(["id": .number(id), "role": .string("user"), "content": .string(text)])
        ])[0]
    }

    func testARequestShowsWithoutWhatTheCallAdded() {
        let said = "(voice) แคปเฉพาะแอปนี้นะ"
        XCTAssertEqual(VoicePromptText.shown(said + recent + lines), said)
        XCTAssertEqual(VoicePromptText.shown("(voice) Post them." + theirs + "Brand only.\nThe new ones"), "(voice) Post them.")
        // Their answer to "send this?", before the blocks or alone.
        let answered = GPTLiveDelegationBridge.adding("Yes, make it \"four\"", to: "Book a table")
        XCTAssertEqual(VoicePromptText.shown(answered), "Book a table")
        XCTAssertEqual(VoicePromptText.shown(answered + theirs + "a table"), "Book a table")
        XCTAssertEqual(VoicePromptText.shown(answered + recent + lines + "\n\nby the window"), "Book a table\n\nby the window")
        XCTAssertEqual(VoicePromptText.line(answered.split(whereSeparator: \.isWhitespace).joined(separator: " ")), "Book a table")
        let job = VoiceBackgroundJobSupervisor.jobPrompt(for: "Book the dentist" + recent + lines + sideChat())
        XCTAssertEqual(VoicePromptText.shown(job), "Book the dentist")
        XCTAssertEqual(VoicePromptText.shown(VoiceBackgroundJobSupervisor.jobPrompt(for: "Book it" + theirs + "book it please" + sideChat(""))), "Book it")
        XCTAssertEqual(VoicePromptText.shown(next + "And the NAS" + recent + lines), "And the NAS")
        let run = VoiceBackgroundJobSupervisor.sideChatContextBlock("Assistant: Report", title: "Nightly", scheduledRun: true)
        XCTAssertEqual(VoicePromptText.shown("What failed?" + run), "What failed?")
    }

    func testWordsAfterABlockStay() {
        XCTAssertEqual(VoicePromptText.shown("(voice) do it" + recent + lines + "\n\nmake it the blue one"), "(voice) do it\n\nmake it the blue one")
        XCTAssertEqual(VoicePromptText.shown("Do it." + theirs + "do that\n\nand hurry" + sideChat()), "Do it.\n\nand hurry")
        // Several messages Hermes joined into one row.
        XCTAssertEqual(
            VoicePromptText.shown("(voice) one" + recent + lines + "\n\ntyped\n\n(voice) two" + recent + lines),
            "(voice) one\n\ntyped\n\n(voice) two"
        )
    }

    /// The home chat's last reply can have paragraphs of its own.
    func testAWrittenReplysParagraphsGoWithTheBlock() {
        let block = VoiceBackgroundJobSupervisor.sideChatContextBlock("User: hi\nAssistant: First.\n\nSecond.", title: "Trip")
        XCTAssertEqual(VoicePromptText.shown("Book it" + block), "Book it")
        XCTAssertEqual(VoicePromptText.shown("Book it" + block + "\n\n(voice) and hurry"), "Book it\n\n(voice) and hurry")
    }

    func testJoinedJobRequestsShowNoBrief() {
        let one = VoiceBackgroundJobSupervisor.jobPrompt(for: "one" + recent + lines)
        XCTAssertEqual(VoicePromptText.shown(one + "\n\n" + next + "two" + recent + lines), "one\n\ntwo")
    }

    func testOrdinaryMessagesStayAsWritten() {
        for text in [
            "Hello", "  padded\n\n[a note]\nUser: x ", "",
            "What is this?\n\n[Recent voice conversation, for context only. Do just the request above.]\nIt shows in my chat",
            "[Recent voice conversation, for context only.]\nUser: hi",
            "What is this?\n\n[Recent voice conversation, for context only.]",
            "What is this?" + theirs,
            VoiceBackgroundJobSupervisor.jobPrompt(for: ""),
        ] {
            XCTAssertEqual(VoicePromptText.shown(text), text)
        }
    }

    /// Two of a call's steers can show the same words: only the one sent counts as saved.
    @MainActor
    func testASavedVoiceSteerIsFoundByWhatWasSent() {
        let sent = "(voice) look" + recent + lines, other = "(voice) look" + theirs + "Brand only."
        let appState = AppState()
        appState.messages = [row(sent, id: 7), row(other, id: 8)].map { message in
            var steer = message
            steer.displayKind = ChatMessage.steerDisplayKind
            return steer
        }
        XCTAssertEqual(appState.persistedSteerIDs(matching: sent), [appState.messages[0].id])
        XCTAssertEqual(appState.persistedSteerIDs(matching: other), [appState.messages[1].id])
        XCTAssertEqual(appState.persistedSteerIDs(matching: "(voice) look"), [])
    }

    func testAStoredRowKeepsWhatHermesGot() {
        let sent = "(voice) look" + recent + lines
        let shown = row(sent)
        XCTAssertEqual(shown.content, "(voice) look")
        XCTAssertEqual(shown.rawContent, sent, "a branch replays all of it")
        XCTAssertEqual(MessageNormalizer.sentText(shown), sent)
        XCTAssertTrue(AppState.rowShowsSubmittedText(shown, submittedText: sent))
        // A typed `[image]` line cuts the stored row's lines off with it.
        let typedImage = "(voice) look\n[image]" + recent + lines
        XCTAssertTrue(AppState.rowShowsSubmittedText(row(typedImage), submittedText: typedImage))
        // Without a row id, its `[image]` stays as text.
        let noID = MessageNormalizer.normalizeMessages([
            .object(["role": .string("user"), "content": .string(typedImage)])
        ])[0]
        XCTAssertTrue(AppState.rowShowsSubmittedText(noID, submittedText: typedImage))
        // After the lines, it's a picture's stand-in and they stay.
        XCTAssertTrue(AppState.rowShowsSubmittedText(row(sent + "\n[image]"), submittedText: sent + "\n[image]"))
        XCTAssertFalse(AppState.rowShowsSubmittedText(row(sent + "\n[image]"), submittedText: "(voice) look\n[image]"))
        // Another request that shows the same words isn't this one.
        let other = "(voice) look" + theirs + "Brand only."
        XCTAssertFalse(AppState.rowShowsSubmittedText(shown, submittedText: other))
        XCTAssertFalse(AppState.rowShowsSubmittedText(shown, submittedText: "(voice) look"))
        var steer = ChatMessage(id: "local-steer-1", role: .user, content: other, timestamp: "").showingVoiceRequest()
        steer.displayKind = ChatMessage.steerDisplayKind
        XCTAssertFalse(AppState.isLocalSteerTwin(steer, of: shown))
        XCTAssertTrue(AppState.isLocalSteerTwin(steer, of: row(other)))
        var steered = ChatMessage(id: "local-steer-2", role: .user, content: sent + "\n[image]", timestamp: "").showingVoiceRequest()
        steered.displayKind = ChatMessage.steerDisplayKind
        XCTAssertTrue(AppState.isLocalSteerTwin(steered, of: row(sent + "\n[image]")))
        // A shared screenshot's stand-in comes after the lines.
        let pictured = row(sent + "\n[screenshot]")
        XCTAssertEqual(pictured.content, "(voice) look")
        XCTAssertEqual(pictured.attachments?.count, 1)
        XCTAssertEqual(MessageNormalizer.sentText(pictured), sent)
        XCTAssertEqual(MessageNormalizer.sentText(row("typed\n[screenshot]")), "typed")
        // A job's files stand ahead of its brief.
        let job = VoiceBackgroundJobSupervisor.jobPrompt(for: "Book it")
        let filed = row("@file:/tmp/a.pdf\n\n" + job)
        XCTAssertEqual(filed.content, "Book it")
        XCTAssertEqual(MessageNormalizer.sentText(filed), job)
        // The row drawn as it's sent reads as the stored one will.
        let local = ChatMessage(id: "local", role: .user, content: sent, timestamp: "").showingVoiceRequest()
        XCTAssertEqual(local.content, shown.content)
        XCTAssertEqual(local.rawContent, sent)
    }

    /// Sent again, a request keeps what it carries for Hermes.
    func testAResentRequestKeepsWhatHermesGot() {
        let sent = "(voice) Post them." + theirs + "Brand only."
        XCTAssertEqual(MessageNormalizer.resendText("@file:/tmp/a.pdf\n" + sent), sent)
        XCTAssertEqual(MessageNormalizer.visibleUserText(sent), "(voice) Post them.")
        // A row made here for a send into a running turn keeps it too.
        XCTAssertEqual(MessageNormalizer.rawVoiceText(sent), sent)
        XCTAssertNil(MessageNormalizer.rawVoiceText("@file:/tmp/a.pdf\nPost them."))
    }

    /// A call's job finds its own reply by the whole message it sent.
    func testAReplyStillNamesTheWholeMessageItAnswers() {
        let sent = "(voice) look" + recent + lines
        let rows: [Any] = [["role": "user", "content": sent], ["role": "assistant", "content": "Done."]]
        XCTAssertEqual(AppState.latestAssistantTurn(inMessageRows: rows)?.prompt, sent)
    }

    func testAListsLineAndTitleAreCutAnywhere() {
        let folded = ("(voice) look" + recent + lines).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for length in 21...folded.count {
            XCTAssertEqual(VoicePromptText.line(String(folded.prefix(length)) + "..."), "(voice) look", "\(length)")
        }
        XCTAssertEqual(VoicePromptText.line("Post them. [The user's own words on the call since…"), "Post them.")
        XCTAssertEqual(VoicePromptText.line("[Background job started from a Conduit voice conversation. Nob..."), "")
        XCTAssertEqual(VoicePromptText.line(next + "And the NAS"), "And the NAS")
        XCTAssertEqual(VoicePromptText.line("First " + next.trimmingCharacters(in: .whitespacesAndNewlines) + " and the NAS"), "First and the NAS")
        XCTAssertEqual(VoicePromptText.line("First [Background job started from a Conduit voice conversation. Nob..."), "First")
        XCTAssertEqual(VoicePromptText.line("Book a table When asked whether to send this, the user sa…"), "Book a table")
        for text in ["He was silent When asked whether to go…", "see [1]", "[SILENT] The build", "a [draft…", "a [Rec…"] {
            XCTAssertEqual(VoicePromptText.line(text), text)
        }

        func session(_ fields: [String: AnyCodable]) -> SessionSummary? {
            MessageNormalizer.normalizeSessions(.array([.object(fields.merging(["id": .string("s")]) { a, _ in a })]), profile: nil).first
        }
        let titled = session(["title": .string("Where am I [Recent voice conv"), "preview": .string(String(folded.prefix(60)) + "...")])
        XCTAssertEqual(titled?.title, "Where am I")
        XCTAssertEqual(titled?.preview, "(voice) look")
        let job = session(["preview": .string("[Background job started from a Conduit voice conversation. Nob...")])
        XCTAssertEqual(job?.title, AppLocalization.string("Untitled conversation"))
        XCTAssertEqual(
            AppState.latestPreviewLine(.init(count: 1, activity: 1, fromUser: true, text: String(folded.prefix(160)))),
            AppLocalization.string("You: \("(voice) look")")
        )
    }
}
