import XCTest
@testable import Conduit

/// A Hermes Desktop plugin's directive (`::richui{id="…"}`, #1522): Conduit
/// shows a card in its place, never the raw line, and names it wherever a
/// reply is read rather than drawn.
///
/// An extension rather than its own class, for the same CI planner reason
/// as the media preview tests.
extension MarkdownLargeDocumentTests {

    private static let richUILine = #"::richui{id="ru-c91286278685"}"#

    // MARK: - Directive grammar

    func testDesktopCard_RichUIDirectiveIsACard() {
        let segments = TranscriptDirectives.segments(in: Self.richUILine)
        guard case .desktopCard(let card)? = segments?.first, segments?.count == 1 else {
            return XCTFail("\(String(describing: segments))")
        }
        XCTAssertEqual(card.plugin, "hermes-rich-ui")
        XCTAssertEqual(card.richUICardID, "ru-c91286278685")
        XCTAssertEqual(card.source, Self.richUILine)
    }

    func testDesktopCard_AnyPluginsDirectiveIsACard() {
        let segments = TranscriptDirectives.segments(in: #"Here: ::widget{name='x' size="2"} done"#)
        XCTAssertEqual(segments?.count, 3)
        guard case .desktopCard(let card)? = segments?[1] else { return XCTFail("\(String(describing: segments))") }
        XCTAssertEqual(card.plugin, "widget")
        XCTAssertNil(card.richUICardID)
    }

    func testDesktopCard_ProseAndCodeStayText() {
        XCTAssertNil(TranscriptDirectives.segments(in: "::selection{color:red}"))
        XCTAssertNil(TranscriptDirectives.segments(in: "::richui{}"))
        XCTAssertNil(TranscriptDirectives.segments(in: #"std::richui{id="ru-c91286278685"}"#))
        XCTAssertNil(TranscriptDirectives.segments(in: #"`::richui{id="ru-c91286278685"}`"#))
        XCTAssertNil(TranscriptDirectives.segments(in: "Use Foo::bar to call it."))
        XCTAssertNil(TranscriptDirectives.segments(in: #"Run `echo ::richui{id="ru-c91286278685"}` here"#))
        XCTAssertNil(TranscriptDirectives.segments(in: #"`` ::richui{id="ru-c91286278685"} ``"#))
        XCTAssertNil(TranscriptDirectives.segments(in: #"Run ``a ` b ::richui{id="ru-c91286278685"}`` here"#))
        // An unmatched backtick opens no span.
        XCTAssertNotNil(TranscriptDirectives.segments(in: #"It's a ` mark ::richui{id="ru-c91286278685"}"#))
    }

    func testDesktopCard_MalformedRichUIIDIsNotRead() {
        guard case .desktopCard(let card)? = TranscriptDirectives.segments(in: #"::richui{id="../../etc"}"#)?.first else {
            return XCTFail("not a card")
        }
        XCTAssertNil(card.richUICardID)
    }

    // MARK: - The plugin's Pulse line (issue 4193)

    func testPulseAdded_LineIsReadFromItsDirective() {
        let segments = TranscriptDirectives.segments(in: #"::conduit-pulse{id="12" at="1796374800"}"#)
        guard case .desktopCard(let card)? = segments?.first, segments?.count == 1 else {
            return XCTFail("\(String(describing: segments))")
        }
        let added = PulseAddedDirective(card)
        XCTAssertEqual(added?.at, Date(timeIntervalSince1970: 1_796_374_800))
        XCTAssertNil(added?.error)
        guard case .desktopCard(let refused)? = TranscriptDirectives.segments(in: #"::conduit-pulse{error="pulse_off"}"#)?.first else {
            return XCTFail("not read")
        }
        XCTAssertEqual(PulseAddedDirective(refused)?.error, "pulse_off")
        XCTAssertNil(PulseAddedDirective(refused)?.at)
    }

    func testPulseAdded_AnotherPluginsCardOrAMalformedLineIsNotOne() {
        for line in [Self.richUILine, #"::conduit-pulse{id="x" at="1796374800"}"#, #"::conduit-pulse{id="12"}"#,
                     #"::conduit-pulse{id="12" at="soon"}"#, #"::conduit-pulse{error=""}"#] {
            guard case .desktopCard(let card)? = TranscriptDirectives.segments(in: line)?.first else {
                return XCTFail("\(line) is no card")
            }
            XCTAssertNil(PulseAddedDirective(card), line)
        }
    }

    func testPulseAdded_LineSaysWhenItComesUpOrWhyNot() throws {
        // The copy is English here, whatever the test host's language.
        let previousLanguage = UserDefaults.standard.object(forKey: AppLanguageStore.defaultsKey)
        UserDefaults.standard.set("en", forKey: AppLanguageStore.defaultsKey)
        defer { UserDefaults.standard.set(previousLanguage, forKey: AppLanguageStore.defaultsKey) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_796_300_000)
        func added(_ line: String) throws -> PulseAddedDirective {
            guard case .desktopCard(let card)? = TranscriptDirectives.segments(in: line)?.first else { XCTFail("not read: \(line)"); throw CancellationError() }
            return try XCTUnwrap(PulseAddedDirective(card))
        }
        let soon = try added(#"::conduit-pulse{id="12" at="1796374800"}"#)
        XCTAssertTrue(soon.line(now: now, calendar: calendar).hasPrefix("Added to Pulse. It comes up "))
        // Read again after its time, it only says it was added.
        XCTAssertEqual(soon.line(now: Date(timeIntervalSince1970: 1_796_400_000), calendar: calendar), "Added to Pulse.")
        XCTAssertEqual(try added(#"::conduit-pulse{error="pulse_off"}"#).line(now: now, calendar: calendar), "Not added to Pulse: Pulse is off.")
        XCTAssertEqual(try added(#"::conduit-pulse{error="something_new"}"#).line(now: now, calendar: calendar), "Not added to Pulse.")
    }

    func testPulseAdded_LineIsNamedOrLeftOutWhereTheReplyIsRead() {
        let reply = "Friday it is.\n\n::conduit-pulse{id=\"12\" at=\"1796374800\"}"
        // Read aloud: the reply's own words say it.
        XCTAssertEqual(TranscriptDirectives.readable(from: reply).trimmingCharacters(in: .whitespacesAndNewlines), "Friday it is.")
        XCTAssertTrue(TranscriptDirectives.naming(in: reply).contains("(a line in the chat says it was added to Pulse)"))
        XCTAssertFalse(TranscriptDirectives.naming(in: reply).contains("Hermes Desktop"))
        // A chat's preview line and a quote say it short, with no time.
        let added = AppLocalization.string("Added to Pulse.", table: .pulse)
        let refused = AppLocalization.string("Not added to Pulse.", table: .pulse)
        XCTAssertEqual(PreviewText.plain("Friday it is. ::conduit-pulse{id=\"12\" at=\"1796374800\"}"), "Friday it is. \(added)")
        XCTAssertEqual(ChatQuote.excerpt(of: reply), "Friday it is. \(added)")
        XCTAssertEqual(ChatQuote.excerpt(of: "Can't.\n\n::conduit-pulse{error=\"past\"}"), "Can't. \(refused)")
    }

    // MARK: - Conduit's own board line

    private static let boardLine = #"::conduit-board{id="cb-0123456789ab"}"#

    func testConduitBoard_LineIsHiddenWhereTheReplyIsDrawn() {
        XCTAssertEqual(TranscriptDirectives.segments(in: Self.boardLine), [])
        XCTAssertEqual(TranscriptDirectives.segments(in: "Here: \(Self.boardLine)"), [.text("Here:")])
        let source = "Your plan:\n\(Self.boardLine)\nAnything else?"
        for recognizesGatewayMedia in [true, false] {
            let blocks = MarkdownParser.parse(source, recognizesGatewayMedia: recognizesGatewayMedia)
            XCTAssertEqual(blocks, [.paragraph("Your plan:"), .paragraph("Anything else?")], "\(blocks)")
        }
        XCTAssertEqual(MarkdownParser.parse("- \(Self.boardLine)"), [])
        XCTAssertEqual(MarkdownParser.parse(Self.boardLine), [], "a reply that's only the line stays empty")
        XCTAssertEqual(MarkdownParser.parse("Here \(Self.boardLine) it is."), [.paragraph("Here it is.")])
        XCTAssertEqual(PinnedReply.excerpt(of: "Your plan:\n\(Self.boardLine)"), "Your plan:")
        // Beside a preview with no host to read it, the preview stays text and the line still goes.
        let besidePreview = MarkdownParser.parse(#"::preview{file="/tmp/a.html"} \#(Self.boardLine)"#)
        XCTAssertEqual(besidePreview, [.paragraph(#"::preview{file="/tmp/a.html"}"#)])
    }

    func testConduitBoard_LineIsNeverSaidOrPreviewed() {
        let text = "Your plan:\n\(Self.boardLine)\nDone."
        XCTAssertEqual(TranscriptDirectives.readable(from: text), "Your plan:\nDone.")
        XCTAssertFalse(VoiceReadBack.plainSpeech(text).contains("conduit-board"))
        XCTAssertFalse(VoiceReadBack.plainSpeech(text).contains(DesktopCardDirective.spokenNote))
        XCTAssertEqual(GatewayMediaTags.namingFiles(in: text), "Your plan:\nDone.")
        XCTAssertEqual(PreviewText.plain("Done. \(Self.boardLine)"), "Done.")
        XCTAssertEqual(ChatQuote.excerpt(of: "Your plan:\n\(Self.boardLine)"), "Your plan:")
    }

    func testConduitBoard_AnExampleStaysAsWritten() {
        XCTAssertNil(TranscriptDirectives.segments(in: "`\(Self.boardLine)`"))
        // Like a card's, a board line is only attributes: anything else stays text.
        XCTAssertNil(TranscriptDirectives.segments(in: "::conduit-board{}"))
        XCTAssertNil(TranscriptDirectives.segments(in: "::conduit-board{color:red}"))
        let fenced = "```\n\(Self.boardLine)\n```"
        XCTAssertEqual(TranscriptDirectives.readable(from: fenced), fenced)
        // A table's cells are table text: drawn as written, so read as written too.
        let table = "| Board | Note |\n| --- | --- |\n| \(Self.boardLine) | the plan |"
        XCTAssertEqual(TranscriptDirectives.readable(from: table), table)
        XCTAssertEqual(TranscriptDirectives.removingBoards(from: table), table)
        // A pin drops only the board line; a preview beside it keeps its own spelling.
        let preview = #"::preview{file='/tmp/a.html' title="Chart"}"#
        XCTAssertEqual(PinnedReply.excerpt(of: "\(preview)\n\(Self.boardLine)"), preview)
    }

    // MARK: - Parsing

    func testDesktopCard_ParsesIntoACardOnEverySurface() {
        let source = "Here are the numbers:\n\(Self.richUILine)\nAnything else?"
        for recognizesGatewayMedia in [true, false] {
            let blocks = MarkdownParser.parse(source, recognizesGatewayMedia: recognizesGatewayMedia)
            XCTAssertEqual(blocks.count, 3, "\(blocks)")
            XCTAssertEqual(blocks.first, .paragraph("Here are the numbers:"))
            guard case .desktopCard(let card) = blocks[1] else { return XCTFail("\(blocks)") }
            XCTAssertEqual(card.richUICardID, "ru-c91286278685")
            XCTAssertEqual(blocks.last, .paragraph("Anything else?"))
        }
    }

    func testDesktopCard_QuotedDirectiveIsAnExample() {
        let blocks = MarkdownParser.parse("> Example: \(Self.richUILine)", recognizesGatewayMedia: true)
        XCTAssertFalse(blocks.contains { if case .desktopCard = $0 { return true } else { return false } }, "\(blocks)")
    }

    func testDesktopCard_PreviewStaysTextWithoutGatewayBesideACard() {
        let blocks = MarkdownParser.parse(#"::preview{file="/tmp/a.html"} \#(Self.richUILine)"#)
        XCTAssertEqual(blocks.first, .paragraph(#"::preview{file="/tmp/a.html"}"#))
        XCTAssertFalse(blocks.contains { if case .htmlPreview = $0 { return true } else { return false } }, "\(blocks)")
    }

    // MARK: - The card's read

    /// What a read answered and how often it was asked.
    private final class CardReads {
        var answer: PluginRead = .failed
        var count = 0
        var now = Date(timeIntervalSince1970: 1_000)
    }

    @MainActor
    func testDesktopCard_AReadIsKeptAndAFailedOneAskedAgainLater() async {
        let key = UUID().uuidString
        let reads = CardReads()
        func read() async -> DesktopCardContent? {
            await DesktopCardContents.content(key: key, path: "/cards/x", now: { reads.now }) { _ in
                reads.count += 1
                return reads.answer
            }
        }
        // Hermes' page still loading: nothing kept, asked again soon.
        reads.answer = .notReady
        let loading = await read()
        XCTAssertNil(loading)
        XCTAssertEqual(DesktopCardContents.retryWait(key: key, now: reads.now), DesktopCardContents.notConnectedRetry)
        // Not there: kept as missing, not asked again inside the interval,
        // and a card on screen waits only for what's left of it.
        reads.answer = .failed
        let missing = await read()
        XCTAssertNil(missing)
        let soon = await read()
        XCTAssertNil(soon)
        XCTAssertEqual(reads.count, 2)
        XCTAssertNil(DesktopCardContents.cached(key: key))
        XCTAssertEqual(DesktopCardContents.retryWait(key: key, now: reads.now + 240), 60)
        // Past the interval with nothing asked (not connected): not every second.
        XCTAssertEqual(DesktopCardContents.retryWait(key: key, now: reads.now + 400), DesktopCardContents.notConnectedRetry)
        // Asked again once the interval has passed, and kept for the launch.
        reads.answer = .json(["ok": true, "card": ["surface": ["createSurface": ["dataModel": ["meta": ["title": " Rents ", "summary": "Up 4%."]]]]]])
        reads.now += DesktopCardContents.retryInterval
        let found = await read()
        XCTAssertEqual(found, DesktopCardContent(title: "Rents", summary: "Up 4%."))
        reads.answer = .failed
        let again = await read()
        XCTAssertEqual(again, found)
        XCTAssertEqual(reads.count, 3)
        XCTAssertEqual(DesktopCardContents.cached(key: key)?.title, "Rents")
    }

    @MainActor
    func testDesktopCard_ACancelledReadKeepsNothing() async {
        let key = UUID().uuidString
        let task = Task { @MainActor in
            await DesktopCardContents.content(key: key, path: "/cards/x") { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return .failed
            }
        }
        let read = await task.value
        XCTAssertNil(read)
        XCTAssertEqual(DesktopCardContents.retryWait(key: key), DesktopCardContents.notConnectedRetry)
    }

    @MainActor
    func testDesktopCard_ACardWithNothingToShowIsMissing() async {
        let key = UUID().uuidString
        let empty = await DesktopCardContents.content(key: key, path: "/cards/x") { _ in
            .json(["ok": true, "card": ["surface": ["createSurface": ["dataModel": ["meta": ["title": "  "]]]]]])
        }
        XCTAssertNil(empty)
        XCTAssertNil(DesktopCardContents.cached(key: key))
    }

    // MARK: - Read, named and previewed

    func testDesktopCard_ReadAloudSaysACardIsThere() {
        let text = "Numbers below.\n\(Self.richUILine)\nDone."
        XCTAssertEqual(TranscriptDirectives.readable(from: text), "Numbers below.\n\(DesktopCardDirective.spokenNote)\nDone.")
        XCTAssertFalse(VoiceReadBack.plainSpeech(text).contains("::richui"))
        // A file tag inside the directive doesn't break it up before it's read.
        let tagged = "Here:\n::widget{file=\"MEDIA:/tmp/a.png\"}"
        XCTAssertTrue(VoiceReadBack.plainSpeech(tagged).contains(DesktopCardDirective.spokenNote))
    }

    func testDesktopCard_VoiceModelsHearItNamed() {
        let named = GatewayMediaTags.namingFiles(in: "Numbers:\n\(Self.richUILine)\n::preview{file=\"/tmp/chart.html\"}")
        XCTAssertEqual(named, "Numbers:\n(a card in the chat made for Hermes Desktop, from hermes-rich-ui)\n(a file in the chat: chart.html)")
    }

    func testDesktopCard_ChatPreviewNamesTheCard() {
        XCTAssertEqual(PreviewText.plain("Done. \(Self.richUILine)"), "Done. \(DesktopCardDirective.previewNote)")
    }

    func testDesktopCard_QuoteChipNamesTheCard() {
        XCTAssertEqual(ChatQuote.excerpt(of: "Rents:\n\(Self.richUILine)"), "Rents: \(DesktopCardDirective.previewNote)")
    }

    func testDesktopCard_FencedCodeStaysAsWritten() {
        let text = "Example:\n```\n\(Self.richUILine)\n```\n\(Self.richUILine)"
        XCTAssertEqual(
            TranscriptDirectives.rewriting(text, preview: { _ in nil }, card: { _ in "CARD" }, written: { _ in nil }, page: nil),
            "Example:\n```\n\(Self.richUILine)\n```\nCARD"
        )
    }

    func testDesktopCard_ListMarkerLeftBehindDrops() {
        let blocks = MarkdownParser.parse("- \(Self.richUILine)")
        XCTAssertEqual(blocks.count, 1, "\(blocks)")
        guard case .desktopCard = blocks.first else { return XCTFail("\(blocks)") }
        // A numbered item's marker goes with it too; a number in prose stays.
        XCTAssertEqual(TranscriptDirectives.segments(in: "2. \(Self.richUILine)")?.count, 1)
        guard case .text("Version 2.")? = TranscriptDirectives.segments(in: "Version 2. \(Self.richUILine)")?.first else {
            return XCTFail("\(String(describing: TranscriptDirectives.segments(in: "Version 2. \(Self.richUILine)")))")
        }
    }

    func testDesktopCard_ALaterListItemIsACardToo() {
        for marker in ["-", "2."] {
            let blocks = MarkdownParser.parse("\(marker == "-" ? "-" : "1.") Here are the results:\n\(marker) \(Self.richUILine)\n\(marker == "-" ? "-" : "3.") Done")
            XCTAssertEqual(blocks.count, 3, "\(blocks)")
            guard case .desktopCard = blocks[1] else { return XCTFail("\(blocks)") }
        }
    }

    func testDesktopCard_ALaterListItemThatIsAPreviewIsAPreview() {
        let blocks = MarkdownParser.parse("- one\n- ::preview{file=\"/tmp/a.html\"}\n- three", recognizesGatewayMedia: true)
        XCTAssertEqual(blocks.count, 3, "\(blocks)")
        guard case .htmlPreview = blocks[1] else { return XCTFail("\(blocks)") }
    }

    // MARK: - The card's text

    func testDesktopCard_ReadsTitleAndSummaryFromTheRecord() {
        let json: [String: Any] = [
            "ok": true,
            "card": [
                "envelope": ["card_id": "ru-c91286278685"],
                "surface": [
                    "version": "v1.0",
                    "createSurface": [
                        "components": [["id": "root", "component": "Card", "title": "Root title"]],
                        "dataModel": ["data": [:], "meta": ["title": " Rent comps ", "summary": "Median rent is $2,100 across 12 listings."]]
                    ]
                ]
            ]
        ]
        XCTAssertEqual(DesktopCardContent(richUIResponse: json), DesktopCardContent(title: "Rent comps", summary: "Median rent is $2,100 across 12 listings."))
    }

    func testDesktopCard_RootTitleWhenMetaHasNone() {
        let json: [String: Any] = [
            "ok": true,
            "card": ["surface": ["createSurface": [
                "components": [["id": "root", "component": "Card", "title": "Root title"]],
                "dataModel": ["meta": ["title": "  "]]
            ]]]
        ]
        XCTAssertEqual(DesktopCardContent(richUIResponse: json), DesktopCardContent(title: "Root title", summary: ""))
    }

    func testDesktopCard_NotFoundIsNoContent() {
        XCTAssertNil(DesktopCardContent(richUIResponse: ["ok": false, "error": "not found"]))
        XCTAssertNil(DesktopCardContent(richUIResponse: ["ok": true, "card": ["surface": ["createSurface": ["dataModel": ["meta": [:]]]]]]))
    }
}
