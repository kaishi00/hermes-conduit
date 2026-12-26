import XCTest

/// Every icon-only button or menu under Conduit/Views and Conduit/Cards has a spoken name, so
/// VoiceOver never reads a bare "Button" or the SF Symbol's name.
///
/// Text-level, like PrivacyManifestTests: it reads the Swift sources, not the
/// view tree. A control is icon-only when an `Image(systemName:` sits within 4
/// lines after a `Button(`, `Button {`, `Menu(`, `Menu {` or `} label: {` line
/// (the owner; a helper such as `sortMenu {` counts as its control). From
/// the image it scans forward until a line indented less than the owner, the
/// next `Button`/`Menu` at the owner's depth, another control's
/// `Image(systemName:` (one with its own owner within 4 lines above) once the
/// label closure has closed, a sibling view at the owner's depth that doesn't
/// continue this control's modifier chain, or 40 lines. An image without an
/// owner, like a large content viewer's icon, belongs to the same control; so
/// does a separate control's image nested 5 or more lines below its owner. A
/// `.accessibilityLabel(` or `.accessibilityHidden(true)` anywhere in that
/// span names it; `Text(` or `Label(` name it only inside the label closure
/// itself. Comments are not view code: the scan reads comment-free source, so
/// a commented-out label doesn't name a control and a comment's body doesn't
/// end its span. `.help(` doesn't count: on iOS it is a hint, not a name.
///
/// A control the heuristic can't see is named elsewhere (a helper whose call
/// sites add the label) goes in `allowed`, keyed by file and trimmed line text
/// so edits above it don't shift the key. An entry that no longer matches a
/// flagged site fails too, so the list never goes stale.
final class AccessibilityLabelAuditTests: XCTestCase {
    struct Site: Equatable {
        let key: String
        let line: Int
    }

    private static let allowed: Set<String> = [
        // reorderArrow(_:enabled:action:); both call sites add
        // "Move <profile> earlier/later".
        "Conduit/Views/ProfilePickerSheet.swift | Image(systemName: systemImage)",
        // HeldMenuButton's UIMenu/UIAction builders: the item's `title:`
        // names it; UIKit reads that, not the image.
        "Conduit/Views/HeldMenuButton.swift | image: systemImage.flatMap { UIImage(systemName: $0) },",
    ]

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ConduitTests
            .deletingLastPathComponent() // repo root
    }

    func testIconOnlyButtonsHaveAccessibilityLabels() throws {
        var flagged: [Site] = []
        for (folder, atLeast) in [("Conduit/Views", 50), ("Conduit/Cards", 5)] {
            let directory = Self.repoRoot.appendingPathComponent(folder)
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
            let root = directory.resolvingSymlinksInPath().path
            var scanned = 0
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                let path = folder + url.resolvingSymlinksInPath().path.dropFirst(root.count)
                let source = try String(contentsOf: url, encoding: .utf8)
                flagged += Self.unnamedIconButtons(in: source, path: path)
                scanned += 1
            }
            XCTAssertGreaterThan(scanned, atLeast, "Found too few view sources under \(directory.path)")
        }

        let unresolved = flagged.filter { !Self.allowed.contains($0.key) }
        XCTAssertTrue(
            unresolved.isEmpty,
            "Icon-only controls without an accessibility label (\(unresolved.count)):\n"
                + unresolved.map { "\($0.key) (line \($0.line))" }.joined(separator: "\n")
        )
        let stale = Self.allowed.subtracting(flagged.map(\.key))
        XCTAssertTrue(stale.isEmpty, "Allowlist entries that match no flagged site:\n" + stale.sorted().joined(separator: "\n"))
    }

    func testFlagsAnIconOnlyButtonWithoutALabel() {
        let source = """
            Button { clear() } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
        """
        XCTAssertEqual(
            Self.unnamedIconButtons(in: source, path: "A.swift"),
            [Site(key: "A.swift | Image(systemName: \"xmark.circle.fill\")", line: 2)]
        )
    }

    func testALabelAfterTheButtonStyleNamesTheButton() {
        // A custom style's name contains "Button"; it must not end the scan
        // before the label below it.
        let source = """
            Button {
                create()
            } label: {
                Image(systemName: "plus")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(!canCreate)
            .accessibilityLabel(AppLocalization.string("New Bot"))
        """
        XCTAssertEqual(Self.unnamedIconButtons(in: source, path: "A.swift"), [])
    }

    func testTextInsideTheLabelNamesTheButton() {
        let source = """
            Button(action: open) {
                Image(systemName: "folder")
                Text("Open")
            }
        """
        XCTAssertEqual(Self.unnamedIconButtons(in: source, path: "A.swift"), [])
    }

    func testALabelAfterALargeContentViewerNamesTheButton() {
        // The viewer's icon belongs to the same control; it must not end the
        // scan before the label below it.
        let source = """
            Button { dictate() } label: {
                Image(systemName: "mic")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityShowsLargeContentViewer {
                Label {
                    Text("Dictate")
                } icon: {
                    Image(systemName: "mic")
                }
            }
            .accessibilityLabel(Text("Dictate"))
        """
        XCTAssertEqual(Self.unnamedIconButtons(in: source, path: "A.swift"), [])
    }

    func testALabelAfterALongModifierStackAndLargeContentViewerNamesTheButton() {
        // Multi-line label modifiers plus a large content viewer can push
        // `.accessibilityLabel` past 25 lines while still belonging to the
        // same button (issue 4066).
        let source = """
            Button {
                dictate()
            } label: {
                Image(systemName: isCapturing ? "mic.fill" : "mic")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    // Pulses from the tap, so a start still waiting on
                    // permission or the microphone shows it's in flight.
                    .symbolEffect(.pulse, isActive: isActive)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 32, height: 32)
                    .conduitGlassControl(
                        cornerRadius: 16,
                        tint: .primary.opacity(0.025),
                        interactive: false
                    )
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // A tap through a short resync does nothing.
            .disabled(!looksAvailable && !isActive)
            .accessibilityShowsLargeContentViewer {
                Label {
                    Text("Dictate")
                } icon: {
                    Image(systemName: isCapturing ? "mic.fill" : "mic")
                }
            }
            .accessibilityLabel(Text("Dictate"))
        """
        XCTAssertEqual(Self.unnamedIconButtons(in: source, path: "A.swift"), [])
    }

    func testANestedNextControlsImageEndsTheSpan() {
        // The next control sits deeper than the owner, so only its image can
        // end the earlier control's span before its label.
        let source = """
            VStack {
                Button { back() } label: {
                    Image(systemName: "chevron.left")
                }
                if showsForward {
                    Button { forward() } label: {
                        Image(systemName: "chevron.right")
                    }
                    .accessibilityLabel("Forward")
                }
            }
        """
        XCTAssertEqual(
            Self.unnamedIconButtons(in: source, path: "A.swift").map(\.line),
            [3]
        )
    }

    func testTheNextControlsLabelDoesNotNameAnEarlierOne() {
        let source = """
            HStack {
                Button { back() } label: {
                    Image(systemName: "chevron.left")
                }
                Button { forward() } label: {
                    Image(systemName: "chevron.right")
                }
                .accessibilityLabel("Forward")
            }
        """
        XCTAssertEqual(
            Self.unnamedIconButtons(in: source, path: "A.swift").map(\.line),
            [3]
        )
    }

    func testABlockCommentsBodyDoesNotEndTheSpan() {
        // A block comment's body isn't a sibling view, even when a line starts
        // at the owner's depth and doesn't begin with an asterisk: it must not
        // end the scan before the control's own label below it.
        let source = """
            Button { clear() } label: {
                Image(systemName: "xmark")
            }
            /*
            This line starts at the owner's depth, unprefixed.
              So does this indented one.
            */
            .accessibilityLabel("Clear")
        """
        XCTAssertEqual(Self.unnamedIconButtons(in: source, path: "A.swift"), [])
    }

    func testANestedBlockCommentStillHidesItsBody() {
        // Swift nests block comments, so the first `*/` isn't the end: the
        // outer comment's remaining body isn't a sibling view either.
        let source = """
            Button { clear() } label: {
                Image(systemName: "xmark")
            }
            /* outer
               /* inner */
               still the outer comment's body
            */
            .accessibilityLabel("Clear")
        """
        XCTAssertEqual(Self.unnamedIconButtons(in: source, path: "A.swift"), [])
    }

    func testALabelAfterABlockCommentOnItsLineNamesTheButton() {
        // The code after a comment's close on the same line still counts.
        let source = """
            Button { clear() } label: {
                Image(systemName: "xmark")
            }
            /* explanation */ .accessibilityLabel("Clear")
        """
        XCTAssertEqual(Self.unnamedIconButtons(in: source, path: "A.swift"), [])
    }

    func testASiblingViewsOwnLabelDoesNotNameAnEarlierButton() {
        // A sibling view at the owner's depth ends the span even when it
        // carries its own `.accessibilityLabel` 26+ lines below the button, so
        // it still sits inside the 40-line window (#4077).
        var lines = [
            "VStack {",
            "    Button { clear() } label: {",
            "        Image(systemName: \"xmark\")",
            "    }",
        ]
        lines += (0..<25).map { "    // padding \($0)" }
        lines += [
            "    Text(\"Status\")",
            "        .accessibilityLabel(\"Status\")",
            "}",
        ]
        XCTAssertEqual(
            Self.unnamedIconButtons(in: lines.joined(separator: "\n"), path: "A.swift").map(\.line),
            [3]
        )
    }

    func testCommentMarkersInStringsDoNotStartAComment() {
        // A `/*` inside a string is text: it can't swallow the rest of the
        // file and hide the unlabeled button below it.
        let source = """
            let marker = "/*"
            Button { clear() } label: {
                Image(systemName: "xmark")
            }
        """
        XCTAssertEqual(
            Self.unnamedIconButtons(in: source, path: "A.swift").map(\.line),
            [3]
        )
    }

    func testASlashSlashInAStringDoesNotEndTheLine() {
        // `.help("https://…")` with the label after it on the same line: the
        // URL's `//` is text, not a comment, so the label still names the
        // control.
        let source = """
            Button { open() } label: {
                Image(systemName: "link")
            }
            .help("https://example.com/docs") .accessibilityLabel("Link")
        """
        XCTAssertEqual(Self.unnamedIconButtons(in: source, path: "A.swift"), [])
    }

    func testARawStringKeepsItsQuotesAndCommentMarkers() {
        // A raw literal's inner quotes don't end it and its `/*` is text, so
        // the labeled button below it is still named.
        let source = """
            let pattern = #"say "hi" at /* once"#
            Button { open() } label: {
                Image(systemName: "globe")
            }
            .accessibilityLabel("Open")
        """
        XCTAssertEqual(Self.unnamedIconButtons(in: source, path: "A.swift"), [])
    }

    func testARawStringsCommentMarkerIsNotACommentEvenWhenItsQuotesPairUp() {
        // `"x"` would pair up under a plain-quote reader, ending the literal
        // before the `/*` and opening a block comment that blanks the button
        // below. Only reading the raw literal whole keeps the button flagged.
        let source = """
            let pattern = #"x" /* y"#
            Button { open() } label: {
                Image(systemName: "globe")
            }
        """
        XCTAssertEqual(
            Self.unnamedIconButtons(in: source, path: "A.swift").map(\.line),
            [3]
        )
    }

    func testAOneLineSiblingLabelDoesNotNameAnEarlierButton() {
        // The one-line form issue #4077 names: the sibling's own label is
        // chained on its line, at the owner's depth. It must still end the
        // span before its label is read.
        let source = """
            VStack {
                Button { clear() } label: {
                    Image(systemName: "xmark")
                }
                Text("Status").accessibilityLabel("Status")
            }
        """
        XCTAssertEqual(
            Self.unnamedIconButtons(in: source, path: "A.swift").map(\.line),
            [3]
        )
    }

    func testFlagsAnIconOnlyLiteralMenuWithoutALabel() {
        // The literal `Menu {` owner, not only a helper whose name ends in it.
        let source = """
            HStack {
                Menu {
                    Image(systemName: "ellipsis.circle")
                }
            }
        """
        XCTAssertEqual(
            Self.unnamedIconButtons(in: source, path: "A.swift").map(\.line),
            [3]
        )
    }

    func testFlagsAnIconOnlyMenuHelperWithoutALabel() {
        // A menu helper whose trailing closure is the label: no `label:`
        // line, so only the Menu owner (matched inside `sortMenu {`) sees
        // the icon.
        let source = """
            HStack {
                sortMenu {
                    Image(systemName: "arrow.up.arrow.down")
                }
            }
        """
        XCTAssertEqual(
            Self.unnamedIconButtons(in: source, path: "A.swift").map(\.line),
            [3]
        )
    }

    // MARK: - Scanner

    private static let owners = ["Button(", "Button {", "Menu(", "Menu {", "} label: {"]
    private static let naming = [".accessibilityLabel(", ".accessibilityHidden(true)"]
    private static let labelContent = ["Text(", "Label("]

    private static func indent(_ line: String) -> Int {
        line.prefix(while: { $0 == " " }).count
    }

    /// The nearest owner line within 4 lines above `index`.
    private static func ownerLine(above index: Int, in lines: [String]) -> Int? {
        (max(0, index - 4)..<index).reversed().first { j in
            owners.contains { lines[j].contains($0) }
        }
    }

    /// `lines` with its comments blanked out: `//` to the end of its line, and
    /// `/* … */` across lines, nested as Swift allows. Code after a comment's
    /// close on the same line is kept, so `/* note */ .accessibilityLabel("X")`
    /// still names its control. A comment is never view code, so it neither
    /// names one nor ends its span.
    ///
    /// String literals are read whole, so a `//` or `/*` inside one is text, not
    /// a comment: a `"https://…"` or a `"/*"` can't hide the rest of the file.
    /// That includes raw literals (`#"…"#`, `##"""…"""##`), whose closing run
    /// carries at least as many `#`s as its opener: Swift ends the literal at
    /// that closer and rejects the surplus `#`s, so requiring exactly as many
    /// would read such a literal as still open and blank the rest of the file.
    /// The scan takes the surplus `#`s with the closer instead.
    ///
    /// Interpolation isn't modelled: a quote inside `\(…)` closes the literal
    /// early and the next one reopens it. A comment marker inside a nested
    /// string there could shift what follows; nothing in `Conduit/Views` does
    /// that today, and the audit's own real-tree assertion is the guard.
    private static func strippingComments(from lines: [String]) -> [String] {
        var blockDepth = 0
        // An open literal: its raw-string hash count (0 for a plain one) and
        // whether it runs over more than one line.
        var openString: (hashes: Int, multiline: Bool)?
        return lines.map { line in
            let characters = Array(line)
            var code: [Character] = []
            var i = 0
            while i < characters.count {
                if blockDepth > 0 {
                    if starts(characters, at: i, "*/") {
                        blockDepth -= 1
                        i += 2
                    } else if starts(characters, at: i, "/*") {
                        blockDepth += 1
                        i += 2
                    } else {
                        i += 1
                    }
                    continue
                }
                if let open = openString {
                    if open.multiline, starts(characters, at: i, "\"\"\""),
                       hashes(characters, at: i + 3) >= open.hashes {
                        code.append(contentsOf: "\"\"\"" + String(repeating: "#", count: open.hashes))
                        openString = nil
                        i += 3 + open.hashes
                    } else if !open.multiline, open.hashes > 0, characters[i] == "\"",
                              hashes(characters, at: i + 1) >= open.hashes {
                        code.append(contentsOf: "\"" + String(repeating: "#", count: open.hashes))
                        openString = nil
                        i += 1 + open.hashes
                    } else if !open.multiline, open.hashes == 0, characters[i] == "\\",
                              i + 1 < characters.count {
                        code.append(characters[i])
                        code.append(characters[i + 1])
                        i += 2
                    } else {
                        if !open.multiline, open.hashes == 0, characters[i] == "\"" {
                            openString = nil
                        }
                        code.append(characters[i])
                        i += 1
                    }
                    continue
                }
                if starts(characters, at: i, "//") { break }
                if starts(characters, at: i, "/*") {
                    blockDepth += 1
                    i += 2
                    continue
                }
                let prefix = hashes(characters, at: i)
                let quote = i + prefix
                if quote < characters.count, characters[quote] == "\"" {
                    let multiline = starts(characters, at: quote, "\"\"\"")
                    code.append(contentsOf: String(repeating: "#", count: prefix))
                    code.append(contentsOf: multiline ? "\"\"\"" : "\"")
                    openString = (prefix, multiline)
                    i = quote + (multiline ? 3 : 1)
                    continue
                }
                code.append(characters[i])
                i += 1
            }
            return String(code)
        }
    }

    /// Whether `token` sits at `index` in `characters`.
    private static func starts(_ characters: [Character], at index: Int, _ token: String) -> Bool {
        let wanted = Array(token)
        guard index >= 0, index + wanted.count <= characters.count else { return false }
        return Array(characters[index..<(index + wanted.count)]) == wanted
    }

    /// How many `#`s run from `index`.
    private static func hashes(_ characters: [Character], at index: Int) -> Int {
        var count = 0
        while index + count < characters.count, characters[index + count] == "#" { count += 1 }
        return count
    }

    /// What a continuation of the control's own expression starts with once
    /// its label closure has closed: a chained modifier, a closer, a `#if`, or
    /// a multi-line string's quotes. Anything else at the owner's depth is a
    /// sibling view. Comments never reach this: the scan reads comment-free
    /// code, so a blank or comment-only line is skipped.
    private static let chainContinuations = [".", "}", ")", "]", "#", "\""]

    private static func continuesTheChain(_ trimmed: String) -> Bool {
        chainContinuations.contains { trimmed.hasPrefix($0) }
    }

    static func unnamedIconButtons(in source: String, path: String) -> [Site] {
        let lines = source.components(separatedBy: "\n")
        let code = strippingComments(from: lines)
        var flagged: [Site] = []
        for (i, line) in lines.enumerated() where code[i].contains("Image(systemName:") {
            guard let owner = ownerLine(above: i, in: code) else { continue }
            let ownerIndent = indent(lines[owner])
            let imageLine = code[i]

            // A name on the image's own line, or label content before it.
            var named = naming.contains(where: { imageLine.contains($0) })
                || labelContent.contains(where: { imageLine.contains($0) })
            if code[owner..<i].contains(where: { l in
                labelContent.contains { l.contains($0) } && !owners.contains { l.contains($0) }
            }) {
                named = true
            }

            var inLabelClosure = true
            var k = i + 1
            while !named, k < lines.count, k <= i + 40 {
                let current = k
                let l = code[k]
                let trimmed = l.trimmingCharacters(in: .whitespaces)
                k += 1
                // A blank line or a comment-only line says nothing about the
                // span; code after a comment's close is still read.
                guard !trimmed.isEmpty else { continue }
                let lineIndent = indent(lines[current])
                if lineIndent < ownerIndent { break }
                if !inLabelClosure {
                    // Another control's image ends the span; an image with no
                    // owner of its own (a large content viewer's icon) doesn't.
                    if l.contains("Image(systemName:"), ownerLine(above: current, in: code) != nil {
                        break
                    }
                    if lineIndent <= ownerIndent, trimmed.hasPrefix("Button") || trimmed.hasPrefix("Menu") {
                        break
                    }
                    // A sibling view at the owner's depth that doesn't continue
                    // this control's chain ends the span before its own label is
                    // read, whether that label is on the next line or chained on
                    // this one: it names itself, not the control above (#4077).
                    if lineIndent == ownerIndent, !continuesTheChain(trimmed) { break }
                }
                if naming.contains(where: { l.contains($0) }) { named = true; break }
                if inLabelClosure {
                    if lineIndent <= ownerIndent, trimmed.hasPrefix("}") {
                        inLabelClosure = false
                        continue
                    }
                    if labelContent.contains(where: { l.contains($0) }) { named = true }
                    continue
                }
            }
            if !named {
                let text = line.trimmingCharacters(in: .whitespaces)
                flagged.append(Site(key: "\(path) | \(text)", line: i + 1))
            }
        }
        return flagged
    }
}
