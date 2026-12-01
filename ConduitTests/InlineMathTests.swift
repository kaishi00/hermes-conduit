import SwiftUI
import XCTest
@testable import Conduit

/// A formula inside a sentence draws in the line, and the standard
/// delimiters read as math (issue 3572).
@MainActor
final class InlineMathTests: XCTestCase {
    private func bridged(_ source: String, font: UIFont = .systemFont(ofSize: 17)) -> NSAttributedString {
        SelectableTextView.bridge(
            InlineMarkdownContent.attributed(source: source, references: .empty),
            defaultFont: font,
            defaultColor: .label,
            linkColor: .link
        )
    }

    private func formulas(in text: NSAttributedString) -> [InlineTextMath] {
        var found: [InlineTextMath] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length), options: []) { value, _, _ in
            if let formula = value as? InlineTextMath { found.append(formula) }
        }
        return found
    }

    private func latex(_ source: String) -> [String] {
        InlineMathMarks.spans(in: source).map(\.latex)
    }

    func testDollarsAndParenthesesDrawAFormulaInTheLine() {
        for source in ["The energy is $E=mc^2$.", "The energy is \\(E=mc^2\\)."] {
            let text = bridged(source)
            XCTAssertEqual(text.string, "The energy is \u{FFFC}.", source)
            let formula = formulas(in: text).first
            XCTAssertEqual(formula?.span.latex, "E=mc^2", source)
            XCTAssertEqual(formula?.span.written, source.dropFirst("The energy is ".count).dropLast().description, source)
            XCTAssertNotNil(formula?.image(forBounds: .zero, textContainer: nil, characterIndex: 0), source)
        }
    }

    func testTheFormulaSitsOnTheLinesBaseline() throws {
        let formula = try XCTUnwrap(formulas(in: bridged("Let $x_1$ be")).first)
        XCTAssertGreaterThan(formula.bounds.width, 0)
        XCTAssertGreaterThan(formula.bounds.height, 0)
        // A subscript's foot below the baseline, as a letter's descender is.
        XCTAssertLessThan(formula.bounds.minY, 0)
        XCTAssertGreaterThan(formula.bounds.maxY, 0)
        // A letter with no descender sits on it, give or take a rounded
        // pixel of the picture.
        let letter = try XCTUnwrap(formulas(in: bridged("Let $x$ be")).first)
        XCTAssertEqual(letter.bounds.minY, 0, accuracy: 1)
        XCTAssertGreaterThan(letter.bounds.maxY, 0)
    }

    func testAFormulaWiderThanItsLineIsScaledToFit() throws {
        let formula = try XCTUnwrap(formulas(in: bridged("So $a+b+c+d+e+f+g+h+i+j+k+l+m+n+o+p$ holds")).first)
        let fitted = formula.fitted(to: 40)
        XCTAssertEqual(fitted.width, 40)
        XCTAssertLessThan(fitted.height, formula.bounds.height)
        XCTAssertEqual(formula.fitted(to: 10_000), formula.bounds)
    }

    func testMarkdownInsideAFormulaIsLeftToTheFormula() {
        let text = bridged("Let $a_1 * b_2 * c$ and $x<y$ hold")
        XCTAssertEqual(formulas(in: text).map(\.span.latex), ["a_1 * b_2 * c", "x<y"])
        XCTAssertEqual(text.string, "Let \u{FFFC} and \u{FFFC} hold")
    }

    func testPricesShellVariablesAndEscapedDollarsStayText() {
        XCTAssertEqual(latex("It costs $5 and $10 today"), [])
        XCTAssertEqual(latex("Use $HOME and $PATH here"), [])
        XCTAssertEqual(latex("A refund of $20,000 or $30,000."), [])
        XCTAssertEqual(latex("No $ x$ spaces $x $ either"), [])
        XCTAssertEqual(latex("Escaped \\$x\\$ stays"), [])
        XCTAssertEqual(bridged("It costs $5 and $10 today").string, "It costs $5 and $10 today")
    }

    func testCodeSpansKeepTheirDelimiters() {
        XCTAssertEqual(latex("Run `echo $x$` then $y$"), ["y"])
        let text = bridged("Run `echo $x$ \\(z\\)` then")
        XCTAssertTrue(formulas(in: text).isEmpty)
        XCTAssertEqual(text.string, "Run echo $x$ \\(z\\) then")
    }

    func testParenthesesRunAcrossALineBreakNotABlankLine() {
        XCTAssertEqual(latex("Across \\(a +\nb\\) a break"), ["a +\nb"])
        XCTAssertEqual(latex("Not across \\(a\n\nb\\) a blank line"), [])
    }

    func testDoubleDollarsInsideASentenceTypesetInDisplayStyle() {
        let spans = InlineMathMarks.spans(in: "so $$\\frac{a}{b}$$ is it")
        XCTAssertEqual(spans.map(\.latex), ["\\frac{a}{b}"])
        XCTAssertEqual(spans.first?.display, true)
    }

    func testAFormulaThatCantBeTypesetKeepsItsSource() {
        let text = bridged("Bad $\\frac{a$ here")
        XCTAssertTrue(formulas(in: text).isEmpty)
        XCTAssertEqual(text.string, "Bad $\\frac{a$ here")
    }

    func testCopyAndAPinnedPassageReadTheFormulaAsWritten() {
        let text = bridged("The energy is \\(E=mc^2\\) here")
        XCTAssertEqual(MarkdownProseRun.copyableText(text).string, "The energy is \\(E=mc^2\\) here")
        XCTAssertEqual(InlineTextPictures.readable(text)?.string, "The energy is \\(E=mc^2\\) here")
    }

    func testACopiedTableReadsTheFormulaAsWritten() {
        let plain = MarkdownTableLayout.plainText(headers: ["Law"], rows: [["$F=ma$"]], references: .empty)
        XCTAssertEqual(plain, "Law\n$F=ma$")
    }

    func testATableCellWithAFormulaDrawsAsText() {
        XCTAssertTrue(MarkdownTableRowView.cellDrawsAsText(
            source: "$F=ma$",
            selectsText: false,
            references: .empty,
            foregroundStyle: .primary,
            usesAccentSurface: false,
            font: .systemFont(ofSize: 15)
        ))
    }

    func testBracketsOnALineOfTheirOwnAreAFormulaBlock() {
        let blocks = MarkdownParser.parse("Block B:\n\\[E=mc^2\\]")
        XCTAssertTrue(blocks.contains { if case .math("E=mc^2") = $0 { return true } else { return false } })
        let dollars = MarkdownParser.parse("Block A:\n$$E=mc^2$$")
        XCTAssertTrue(dollars.contains { if case .math("E=mc^2") = $0 { return true } else { return false } })
    }

    func testDoubleDollarsMayHaveSpacesInside() {
        XCTAssertEqual(latex("so $$ x+y $$ holds"), ["x+y"])
        XCTAssertEqual(latex("so $$  $$ holds"), [])
    }

    func testALinksAddressIsNeverAFormula() {
        XCTAssertEqual(latex("[price $x$](https://example.com/?a=$b$c)"), ["x"])
        XCTAssertEqual(latex("[go](https://example.com/$x$)"), [])
    }

    func testABackslashEndingTheLineEndsTheSearch() {
        XCTAssertEqual(latex("$a\\\nb$"), [])
    }

    func testAVeryLongFormulaStaysAsWritten() {
        let long = String(repeating: "x+", count: 400) + "x"
        XCTAssertEqual(latex("so $\(long)$ holds"), [])
        XCTAssertEqual(latex("so \\(\(long)\\) holds"), [])
    }

    func testALineOfOnlyDollarsIsNoFormulaBlock() {
        let blocks = MarkdownParser.parse("$$$$$$")
        XCTAssertFalse(blocks.contains { if case .math = $0 { return true } else { return false } })
    }

    func testABlockMayCarryItsFirstAndLastLinesOnTheDelimiters() {
        let blocks = MarkdownParser.parse("Then:\n$$\\begin{aligned}\na &= b\n\\end{aligned}$$\nAfter")
        XCTAssertTrue(blocks.contains { if case .math("\\begin{aligned}\na &= b\n\\end{aligned}") = $0 { return true } else { return false } })
        XCTAssertTrue(blocks.contains { if case .paragraph("After") = $0 { return true } else { return false } })
        // Without a close before a blank line it's a paragraph.
        let price = MarkdownParser.parse("$$5 is the price\nfor two\n\nAfter")
        XCTAssertFalse(price.contains { if case .math = $0 { return true } else { return false } })
    }

    func testVoiceOverAndAPicturesAltTextReadTheFormulaAsWritten() throws {
        let formula = try XCTUnwrap(formulas(in: bridged("Let $x$ be")).first)
        XCTAssertEqual(formula.accessibilityLabel, "$x$")
        let text = bridged("[![$x$](https://example.org/icon.png) Open](https://example.org)")
        var alts: [String] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length), options: []) { value, _, _ in
            if let picture = value as? InlineTextPicture { alts.append(picture.readableText) }
        }
        XCTAssertEqual(alts, ["$x$"])
    }

    func testABlockCarryingItsFirstLineLooksForItsCloseWithin200Lines() {
        func isMath(_ inner: Int) -> Bool {
            let source = "$$a\n" + String(repeating: "b\n", count: inner) + "c$$"
            return MarkdownParser.parse(source).contains { if case .math = $0 { return true } else { return false } }
        }
        // The close on the 200th line after the opener, then on the 201st.
        XCTAssertTrue(isMath(199))
        XCTAssertFalse(isMath(200))
    }

    func testEveryLinkAddressAndALineOfOnlyDollarsStayText() {
        XCTAssertEqual(latex("see <https://example.com/$x$> and $y$"), ["y"])
        XCTAssertEqual(latex("see https://example.com/?q=$filter$ now"), [])
        XCTAssertEqual(latex("get ftp://example.com/$x$ end"), [])
        // A bare address ends at a `)` it didn't open, and keeps one it did (issue 3612).
        XCTAssertEqual(latex("see (https://example.com/)$x$ end"), ["x"])
        XCTAssertEqual(latex("see https://example.com/a_(b)$x$ end"), [])
        XCTAssertEqual(latex("[1]: https://example.com/$draft$"), [])
        let blocks = MarkdownParser.parse("$$$\nx$$")
        XCTAssertFalse(blocks.contains { if case .math = $0 { return true } else { return false } })
    }

    func testManyUnclosedParenthesesStayTextQuickly() {
        let source = String(repeating: "\\(a ", count: 20_000)
        XCTAssertEqual(latex(source), [])
        XCTAssertEqual(latex("\\(" + String(repeating: " ", count: 1_300) + "x\\)"), [])
    }

    func testAFormulaMayHoldAnAddressAndAFootnoteIsNoAddress() {
        XCTAssertEqual(latex("so $$\\text{docs: https://example.com/a}$$ holds"), ["\\text{docs: https://example.com/a}"])
        XCTAssertEqual(latex("see https://example.com/?a=$b$c now"), [])
        XCTAssertEqual(latex("only $5 at https://example.com/buy$ today"), [])
        XCTAssertEqual(latex("[^1]: The energy is $E=mc^2$."), ["E=mc^2"])
    }

    /// Issue 3591: a formula around a whole link is no formula, a definition
    /// that continues a paragraph keeps its formula, and an address may touch
    /// a formula's close.
    func testLinkAddressEdgeCases() {
        // A label with brackets one level deep, or an escaped one, is still a whole link.
        XCTAssertEqual(latex("see $[the [main] branch](https://example.com)$ here"), [])
        XCTAssertEqual(latex("see $[a\\]b](https://example.com)$ here"), [])
        // A refused pair's close opens nothing.
        XCTAssertEqual(latex("so $$[docs](/help)$$ and $$x$$ holds"), ["x"])
        // Even when a formula in the label stops the scan before it.
        XCTAssertEqual(latex("so $$[a $y$ b](/help)$$ and $$z$$ holds"), ["y", "z"])
        // A dollar after the link that couldn't have closed the pair is left to open its own.
        XCTAssertEqual(latex("so $[a $y$ b](/help)$$x$$ holds"), ["y", "x"])
        // Issue 3624: the scan goes on past the label, through the address,
        // and the first close it would take is the pair's: with text or a
        // space before the link, and with a space before the close.
        XCTAssertEqual(latex("so $$x [a $y$ b](/help)$$ and $$z$$ holds"), ["y", "z"])
        XCTAssertEqual(latex("so $$ [a $y$ b](/help)$$ and $$z$$ holds"), ["y", "z"])
        XCTAssertEqual(latex("so $$[a $y$ b](/help) $$z$$ holds"), ["y"])
        // A dollar in the address would have been the close, so the one
        // after the link opens its own formula.
        XCTAssertEqual(latex("so $[a $y$ b](/x$?q)$(x)$ end"), ["y", "(x)"])
        // A definition after a thematic break is taken out of the text.
        XCTAssertEqual(latex("Intro\n\n---\n[id]: /target/$x$"), [])
        XCTAssertEqual(latex("see $[docs](https://example.com)$ here"), [])
        XCTAssertEqual(latex("so $a$ and [docs](https://example.com)"), ["a"])
        XCTAssertEqual(latex("see $[docs](/help)$ here"), [], "a relative link held whole")
        XCTAssertEqual(latex("Let $\\text{](x)}$ hold"), ["\\text{](x)}"], "no label, no link")
        XCTAssertEqual(latex("# Heading\n[id]: /target/$x$"), [], "a definition after a heading is one")
        XCTAssertEqual(latex("The values:\n[Speed]: $v = d/t$"), ["v = d/t"])
        XCTAssertEqual(latex("[1]: https://example.com/a\n[2]: https://example.com/$b$"), [])
        XCTAssertEqual(latex("so \\(\\text{https://example.com}\\) holds"), ["\\text{https://example.com}"])
        // A single dollar may be part of an address, so one touching it stays as written; $$…$$ doesn't.
        XCTAssertEqual(latex("so $\\text{https://example.com}$ holds"), [])
        XCTAssertEqual(latex("so $$\\text{https://example.com}$$ holds"), ["\\text{https://example.com}"])
    }
}
