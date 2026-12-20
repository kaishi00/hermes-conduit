//
//  MarkdownFormattingTests.swift
//  ConduitTests
//
//  The Markdown editors' formatting buttons (desktop#2066): each formats only
//  the selection and leaves the rest of the file as it was. The cases are the
//  desktop's own (test/documentFormat.test.ts), so a file formatted on either
//  app comes out the same.
//

import UIKit
import XCTest
@testable import Conduit

final class MarkdownFormattingTests: XCTestCase {
    private func format(_ text: String, _ start: Int, _ end: Int, _ kind: MarkdownFormat) -> (text: String, selected: String, edit: MarkdownFormatEdit) {
        let edit = MarkdownFormatting.edit(text, selection: NSRange(location: min(start, end), length: abs(end - start)), format: kind)
        let result = edit.applied(to: text)
        return (result, (result as NSString).substring(with: edit.selection), edit)
    }

    private func offset(of word: String, in text: String) -> Int {
        (text as NSString).range(of: word).location
    }

    func testBoldFormatsOnlyTheSelectionAndTogglesBackOff() {
        let original = "# Brief\n\nFirst second.\n\n[Keep](https://example.test)\n"
        let start = offset(of: "second", in: original)
        let bold = format(original, start, start + 6, .bold)
        XCTAssertEqual(bold.text, original.replacingOccurrences(of: "second", with: "**second**"))
        XCTAssertEqual(bold.selected, "second")
        let again = MarkdownFormatting.edit(bold.text, selection: bold.edit.selection, format: .bold)
        XCTAssertEqual(again.applied(to: bold.text), original)
    }

    func testItalicTogglesIndependentlyOfBold() {
        let bold = format("word", 0, 4, .bold)
        let both = MarkdownFormatting.edit(bold.text, selection: bold.edit.selection, format: .italic)
        let bothText = both.applied(to: bold.text)
        XCTAssertEqual(bothText, "***word***")
        let italicOff = MarkdownFormatting.edit(bothText, selection: both.selection, format: .italic)
        XCTAssertEqual(italicOff.applied(to: bothText), "**word**")
        XCTAssertEqual(italicOff.selection, bold.edit.selection)
        let boldOff = MarkdownFormatting.edit(bothText, selection: both.selection, format: .bold)
        XCTAssertEqual(boldOff.applied(to: bothText), "*word*")
    }

    func testPartOfABoldOrItalicPhraseLeavesItAndTheRestKeepsIt() {
        // desktop#2096: the desktop's cases.
        func at(_ text: String, _ part: String, _ kind: MarkdownFormat, file: StaticString = #filePath, line: UInt = #line) -> String {
            let start = offset(of: part, in: text)
            let result = format(text, start, start + (part as NSString).length, kind)
            XCTAssertEqual(result.selected, part, file: file, line: line)
            return result.text
        }
        XCTAssertEqual(at("**hello world**", "world", .bold), "**hello** world")
        XCTAssertEqual(at("**hello world**", "hello", .bold), "hello **world**")
        XCTAssertEqual(at("say **hello big world** now", "big", .bold), "say **hello** big **world** now")
        XCTAssertEqual(at("*hello world*", "world", .italic), "*hello* world")
        // Bold and italic together: each button takes out only its own mark.
        XCTAssertEqual(at("***word here***", "here", .italic), "***word* here**")
        XCTAssertEqual(at("***word here***", "word", .bold), "*word **here***")
        // The run's leftover star pairs with the closing one: here stays
        // italic, word stays bold and italic.
        XCTAssertEqual(at("***word here***", "here", .bold), "***word** here*")
        // Outside any phrase, or across lines, it still wraps the selection.
        XCTAssertEqual(at("**hello** world", "world", .bold), "**hello** **world**")
        XCTAssertEqual(at("**a\nb c**", "b", .bold), "**a\n**b** c**")
        // A phrase holding other marks, a selection across two phrases and
        // escaped stars aren't split (#4957's review).
        XCTAssertEqual(at("**hello *big world* now**", "world", .bold), "**hello *big **world*** now**")
        XCTAssertEqual(at("**one two** plain **three four**", "two** plain **three", .bold),
                       "**one **two** plain **three** four**")
        XCTAssertEqual(at(#"\*hello world\*"#, "world", .italic), #"\*hello *world*\*"#)
        // A mark the split would write where it can't count (before a comma
        // or an escaped star, after a backslash), or stars that aren't marks
        // (2 * 3), wrap the selection as before.
        XCTAssertEqual(at(#"**ab\*c**"#, "ab", .bold), #"****ab**\*c**"#)
        XCTAssertEqual(at("**hello, world**", "hello", .bold), "****hello**, world**")
        XCTAssertEqual(at(#"**hello\ world**"#, "world", .bold), #"**hello\ **world****"#)
        XCTAssertEqual(at("2 * 3 * 4", "3", .italic), "2 * *3* * 4")
        // A line with a code span, or a phrase holding an underscore mark,
        // wraps; an emoji beside a moved mark is a symbol, so the mark
        // wouldn't count there either.
        XCTAssertEqual(at("`**hello world**`", "world", .bold), "`**hello **world****`")
        XCTAssertEqual(at("**hello _big tall world_ now**", "tall", .bold), "**hello _big **tall** world_ now**")
        XCTAssertEqual(at("**hello🙂world**", "world", .bold), "**hello🙂**world****")
        // An escaped line break still ends the line, so nothing after it closes the phrase.
        XCTAssertEqual(at("**hello world\\\nnext**", "world", .bold), "**hello **world**\\\nnext**")
        XCTAssertEqual(at("**hello world\\\rnext**", "world", .bold), "**hello **world**\\\rnext**")
        // Code whose backticks or fences are on other lines is code too
        // (#4967): a fenced block or a paragraph with a code span wraps, and
        // a phrase after a closed fence still splits.
        XCTAssertEqual(at("```\n**hello world**\n```", "world", .bold), "```\n**hello **world****\n```")
        XCTAssertEqual(at("~~~ md\n**hello world**\n~~~", "world", .bold), "~~~ md\n**hello **world****\n~~~")
        XCTAssertEqual(at("> ```\n> **hello world**\n> ```", "world", .bold), "> ```\n> **hello **world****\n> ```")
        XCTAssertEqual(at("`code\n**hello world**\nmore`", "world", .bold), "`code\n**hello **world****\nmore`")
        XCTAssertEqual(at("```\ncode\n```\n**hello world**", "world", .bold), "```\ncode\n```\n**hello** world")
        XCTAssertEqual(at("`code`\n\n**hello world**", "world", .bold), "`code`\n\n**hello** world")
        // A fence opened in a quote ends with the quote (#5010's review).
        XCTAssertEqual(at("> ~~~\n> code\n\n**hello world**", "world", .bold), "> ~~~\n> code\n\n**hello** world")
        XCTAssertEqual(at("**hello world**\r\n`code`", "world", .bold), "**hello** world\r\n`code`")
        // A fence ends with its own quote depth and closes only at it, under
        // four columns past its indent; a heading ends the paragraph.
        XCTAssertEqual(at("> > ~~~\n> > code\n> **hello world**", "world", .bold), "> > ~~~\n> > code\n> **hello** world")
        XCTAssertEqual(at("~~~\n> ~~~\n~~~\n**hello world**", "world", .bold), "~~~\n> ~~~\n~~~\n**hello** world")
        XCTAssertEqual(at("~~~\n    ~~~\n~~~\n**hello world**", "world", .bold), "~~~\n    ~~~\n~~~\n**hello** world")
        XCTAssertEqual(at("```\n> ```\n**hello world**\n```", "world", .bold), "```\n> ```\n**hello **world****\n```")
        XCTAssertEqual(at(" ~~~\n    ~~~\n**hello world**\n ~~~", "world", .bold), " ~~~\n    ~~~\n**hello **world****\n ~~~")
        // A list item's fence is code to its item's end.
        XCTAssertEqual(at("- ~~~\n  **hello world**\n  ~~~", "world", .bold), "- ~~~\n  **hello **world****\n  ~~~")
        XCTAssertEqual(at("1. ```\n   **hello world**\n   ```", "world", .bold), "1. ```\n   **hello **world****\n   ```")
        XCTAssertEqual(at("- ~~~\n  code\n  ~~~\n\n**hello world**", "world", .bold), "- ~~~\n  code\n  ~~~\n\n**hello** world")
        XCTAssertEqual(at("- ~~~\n  code\n\n**hello world**", "world", .bold), "- ~~~\n  code\n\n**hello** world")
        XCTAssertEqual(at("-\t~~~\n    **hello world**\n    ~~~", "world", .bold), "-\t~~~\n    **hello **world****\n    ~~~")
        XCTAssertEqual(at("- - ~~~\n    **hello world**\n    ~~~", "world", .bold), "- - ~~~\n    **hello **world****\n    ~~~")
        XCTAssertEqual(at("- > ~~~\n  > **hello world**\n  > ~~~", "world", .bold), "- > ~~~\n  > **hello **world****\n  > ~~~")
        XCTAssertEqual(at("- >\t~~~\n  > **hello world**\n  > ~~~", "world", .bold), "- >\t~~~\n  > **hello **world****\n  > ~~~")
        XCTAssertEqual(at("- ~~~\n  > **hello world**\n  ~~~", "world", .bold), "- ~~~\n  > **hello **world****\n  ~~~")
        XCTAssertEqual(at("> - ~~~\n>\n>   **hello world**\n>   ~~~", "world", .bold), "> - ~~~\n>\n>   **hello **world****\n>   ~~~")
        XCTAssertEqual(at("# `title`\n**hello world**", "world", .bold), "# `title`\n**hello** world")
        XCTAssertEqual(at("**hello world**\n## `title`", "world", .bold), "**hello** world\n## `title`")
        // A CR alone ends a line as an LF does; a CRLF ends one line.
        XCTAssertEqual(at("**hello\rworld**", "world", .bold), "**hello\r**world****")
        XCTAssertEqual(at("**hello\rworld**", "hello", .bold), "****hello**\rworld**")
        XCTAssertEqual(at("**hello world**\r\nnext", "world", .bold), "**hello** world\r\nnext")
        // An even run of backslashes is escaped backslashes and escapes no
        // mark, so the phrase splits; an odd run still escapes it.
        XCTAssertEqual(at(#"**hello\\ world**"#, "world", .bold), #"**hello\\** world"#)
        XCTAssertEqual(at(#"**hello\\ world**"#, #"hello\\"#, .bold), #"hello\\ **world**"#)
        XCTAssertEqual(at(#"**hello\\\ world**"#, "world", .bold), #"**hello\\\ **world****"#)
        // UTF-16 offsets, as the text view counts.
        XCTAssertEqual(at("**🙂 hi there**", "there", .bold), "**🙂 hi** there")
        // A code span beside the phrase doesn't cover it, so the phrase still splits; a code span
        // inside or around it wraps as before, and stars in a code span beside it don't pair in the
        // star scans (#4967's comment, the desktop's cases).
        XCTAssertEqual(at("**hello world** and `code`", "world", .bold), "**hello** world and `code`")
        XCTAssertEqual(at("`code` and **hello world**", "world", .bold), "`code` and **hello** world")
        XCTAssertEqual(at("**hello `code` world**", "world", .bold), "**hello `code` **world****")
        XCTAssertEqual(at("`**` and **hello world**", "world", .bold), "`**` and **hello** world")
        XCTAssertEqual(at("*code*\n**hello world**", "world", .bold), "*code*\n**hello** world")
        XCTAssertEqual(at("**hello world**\n`code`", "world", .bold), "**hello** world\n`code`")
        XCTAssertEqual(at("`**` and *hello world*", "world", .italic), "`**` and *hello* world")
        // Code span pairs across an empty list item, covering the phrase on either side; a
        // separate code span after the phrase doesn't block its split.
        XCTAssertEqual(at("`a\n*\n**hello world**\n`", "world", .bold), "`a\n*\n**hello **world****\n`")
        XCTAssertEqual(at("`a **hello world**\n*\n`", "world", .bold), "`a **hello **world****\n*\n`")
        XCTAssertEqual(at("**hello world**\n*\n`code`", "world", .bold), "**hello** world\n*\n`code`")
        XCTAssertEqual(at("- `a\n**hello world**`", "world", .bold), "- `a\n**hello **world****`")
    }

    func testNothingSelectedInsertsAPlaceholderToTypeOver() {
        let bold = format("a  b", 2, 2, .bold)
        XCTAssertEqual(bold.text, "a **text** b")
        XCTAssertEqual(bold.selected, "text")
    }

    func testATableGoesAfterTheSelectionWithoutReplacingIt() {
        let original = "Important prose\n\nMore prose"
        let table = format(original, 0, 9, .table)
        XCTAssertTrue(table.text.contains("Important prose\n\n| Column 1 | Column 2 |"))
        XCTAssertTrue(table.text.contains("\n\nMore prose"))
        XCTAssertEqual(table.selected, "Column 1")
    }

    func testALinkEscapesItsLabelAndSelectsThePlaceholderAddress() {
        let link = format("see [a] next", 4, 7, .link)
        XCTAssertEqual(link.text, "see [\\[a\\]](https://) next")
        XCTAssertEqual(link.selected, "https://")
    }

    func testHeadingsAndListsMarkOnlyTheSelectedLines() {
        XCTAssertEqual(format("one\ntwo\nthree", 5, 5, .heading).text, "one\n## two\nthree")
        XCTAssertEqual(format("one\ntwo\nthree", 1, 6, .list).text, "- one\n- two\nthree")
        XCTAssertEqual(format("### Old", 2, 2, .heading).text, "## Old")
        XCTAssertEqual(format("- done", 0, 0, .list).text, "- done")
    }

    func testASelectionEndingAtALinesStartLeavesThatLineAlone() {
        let lines = "one\ntwo\nthree"
        XCTAssertEqual(format(lines, 0, 4, .list).text, "- one\ntwo\nthree")
        XCTAssertEqual(format(lines, 8, 0, .heading).text, "## one\n## two\nthree")
        XCTAssertEqual(format(lines, 4, 4, .heading).text, "one\n## two\nthree")
        XCTAssertTrue(format(lines, 0, 4, .table).text.hasSuffix("\n\ntwo\nthree"))
    }

    func testBlankLinesKeepTheSelectionInsideTheText() {
        for kind in [MarkdownFormat.heading, .list] {
            let edit = MarkdownFormatting.edit("\n\nnext", selection: NSRange(location: 0, length: 2), format: kind)
            XCTAssertEqual(edit.applied(to: "\n\nnext"), "\n\nnext")
            XCTAssertGreaterThanOrEqual(edit.selection.length, 0)
            XCTAssertLessThanOrEqual(NSMaxRange(edit.selection), ("\n\nnext" as NSString).length)
        }
    }

    func testATableAfterAParagraphKeepsTheOneBlankLineThere() {
        let table = format("line1\n\nline2", 0, 5, .table)
        XCTAssertEqual(table.text, "line1\n\n" + MarkdownFormatting.tableTemplate + "\n\nline2")
    }

    func testRangesCountUTF16AsTheTextViewDoes() {
        // An emoji is two UTF-16 units: the selection after it still lands on the word.
        let text = "😀 word"
        let bold = format(text, 3, 7, .bold)
        XCTAssertEqual(bold.text, "😀 **word**")
        XCTAssertEqual(bold.selected, "word")
    }
}

/// The editor's side: a button's edit reaches the draft through the text
/// view's delegate, and a format that changes nothing leaves the selection.
@MainActor
final class MarkdownEditingControllerTests: XCTestCase {
    private final class DraftProbe: NSObject, UITextViewDelegate {
        var text: String?
        func textViewDidChange(_ textView: UITextView) { text = textView.text }
    }

    func testABoldEditReachesTheDraftAndSelectsTheWords() {
        let view = UITextView()
        let probe = DraftProbe()
        view.delegate = probe
        view.text = "a word"
        view.selectedRange = NSRange(location: 2, length: 4)
        let controller = MarkdownEditingController()
        controller.textView = view
        controller.apply(.bold)
        XCTAssertEqual(view.text, "a **word**")
        XCTAssertEqual(probe.text, "a **word**")
        XCTAssertEqual(view.selectedRange, NSRange(location: 4, length: 4))
    }

    func testAFormatThatChangesNothingKeepsTheSelection() {
        let view = UITextView()
        let probe = DraftProbe()
        view.delegate = probe
        view.text = "- item"
        view.selectedRange = NSRange(location: 6, length: 0)
        let controller = MarkdownEditingController()
        controller.textView = view
        controller.apply(.list)
        XCTAssertEqual(view.text, "- item")
        XCTAssertNil(probe.text)
        XCTAssertEqual(view.selectedRange, NSRange(location: 6, length: 0))
    }
}
