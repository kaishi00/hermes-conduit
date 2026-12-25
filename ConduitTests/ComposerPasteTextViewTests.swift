import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import XCTest
@testable import Conduit

@MainActor
final class ComposerPasteTextViewTests: XCTestCase {
    // Tests that mutate UIPasteboard.general wrap their body in
    // withClearedGeneralPasteboard so they start from a known-empty clipboard
    // and leave nothing behind. A suite-wide setUp()/tearDown()
    // used to round-trip UIPasteboard.general.items around every test —
    // including the purely in-memory NSItemProvider tests below — and the
    // .items getter is the dangerous half: it materializes whatever the
    // simulator clipboard holds (content this app did not write), which can
    // block indefinitely on CI simulators. XCTest logs "Test Case ... started"
    // before setUp() returns, so the stall presents as a stuck first test
    // rather than a hung pasteboard read. Writes and clears are safe, so
    // isolation here uses clears only — never an unsolicited read.

    /// A suggestion pick (a slash command, an @mention) replaces the draft
    /// with the cursor after what it put in, wherever the cursor was, so
    /// the next word follows the pick (issue 2048).
    func testAPickedSuggestionPutsTheCursorAfterIt() {
        var value = ""
        let identity = UUID()
        let editor = ComposerPasteTextView(
            text: Binding(get: { value }, set: { value = $0 }),
            isFocused: .constant(false),
            measuredHeight: .constant(44),
            enabled: true,
            onPastedImage: { _ in },
            onPastedImageError: { _ in },
            editorIdentity: identity
        )
        let coordinator = ComposerPasteTextView.Coordinator(editor)
        let textView = ImagePasteTextView()
        coordinator.apply(text: "/skil", programmaticRevision: 1, editorIdentity: identity, to: textView)
        textView.selectedRange = NSRange(location: 5, length: 0)

        coordinator.apply(text: "/skill-scout ", programmaticRevision: 2, cursorAtEnd: true, editorIdentity: identity, to: textView)
        XCTAssertEqual(textView.text, "/skill-scout ")
        XCTAssertEqual(textView.selectedRange, NSRange(location: 13, length: 0))

        // Moved back into the word first, the pick still ends after it.
        coordinator.apply(text: "hi @ra", programmaticRevision: 3, editorIdentity: identity, to: textView)
        textView.selectedRange = NSRange(location: 1, length: 0)
        coordinator.apply(text: "hi @raiden ", programmaticRevision: 4, cursorAtEnd: true, editorIdentity: identity, to: textView)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 11, length: 0))
    }

    /// Long dictation writes put the cursor at the end and scroll the box to
    /// keep the newest words in view, as typing does (#3901).
    func testDictationScrollsTheNewestWordsIntoView() {
        var value = ""
        let identity = UUID()
        let editor = ComposerPasteTextView(
            text: Binding(get: { value }, set: { value = $0 }),
            isFocused: .constant(false),
            measuredHeight: .constant(120),
            enabled: true,
            onPastedImage: { _ in },
            onPastedImageError: { _ in },
            editorIdentity: identity
        )
        let coordinator = ComposerPasteTextView.Coordinator(editor)
        let textView = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 220, height: 120))
        textView.font = .preferredFont(forTextStyle: .body)
        textView.isScrollEnabled = true

        // A replacement that keeps the cursor in place does not schedule a
        // scroll to the end.
        coordinator.apply(text: "short", programmaticRevision: 1, cursorAtEnd: false, editorIdentity: identity, to: textView)
        XCTAssertFalse(textView.revealsCaretOnLayout)

        let longDictation = (1...30).map { "Dictated sentence number \($0) keeps going." }.joined(separator: "\n")
        coordinator.apply(text: longDictation, programmaticRevision: 2, cursorAtEnd: true, editorIdentity: identity, to: textView)
        XCTAssertTrue(textView.revealsCaretOnLayout)

        textView.layoutIfNeeded()
        XCTAssertFalse(textView.revealsCaretOnLayout)
        XCTAssertGreaterThan(textView.contentSize.height, textView.bounds.height)
        XCTAssertGreaterThan(textView.contentOffset.y, 0, "dictation must scroll the box down to the newest words")

        // A pending caret reveal (while the view has zero height) is cleared
        // when a later replacement keeps the cursor in place rather than
        // asking to scroll to the end.
        let unmeasured = ImagePasteTextView(frame: .zero)
        coordinator.apply(text: "dictated", programmaticRevision: 3, cursorAtEnd: true, editorIdentity: identity, to: unmeasured)
        XCTAssertTrue(unmeasured.revealsCaretOnLayout)
        coordinator.apply(text: "restored draft", programmaticRevision: 4, cursorAtEnd: false, editorIdentity: identity, to: unmeasured)
        XCTAssertFalse(unmeasured.revealsCaretOnLayout, "a cursorAtEnd:false replacement must clear a stale caret reveal")
    }

    /// ⌘V in a transcript on a Mac goes to the composer's field once it has
    /// focus, and only to one that takes text (issue 1692).
    func testTranscriptPasteReachesOnlyAComposerFieldThatTakesText() {
        let field = ReturnKeyTextView(frame: .zero, textContainer: nil)
        let paste = #selector(ReturnKeyTextView.pasteFromTranscript(_:))
        field.isEditable = true
        XCTAssertTrue(field.canPerformAction(paste, withSender: nil))
        field.isEditable = false
        XCTAssertFalse(field.canPerformAction(paste, withSender: nil))
    }

    /// A chat or room switch drops a transcript paste still waiting for
    /// its field's focus, so it can't land in the next conversation.
    func testAChatSwitchDropsATranscriptPasteStillWaiting() {
        ReturnKeyTextView.pasteOnceFocused()
        XCTAssertTrue(ReturnKeyTextView.hasPendingPaste)
        ReturnKeyTextView.cancelPendingPaste()
        XCTAssertFalse(ReturnKeyTextView.hasPendingPaste)
    }

    func testAPastedImageLinkThatAnsweredWithAPageIsRefused() {
        XCTAssertNil(PastedRemoteImage.image(from: Data("<html><body>Not found</body></html>".utf8)))
    }

    func testAPastedImageLinkKeepsThePicturesOwnType() {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        XCTAssertEqual(PastedRemoteImage.image(from: jpeg), PastedImage(data: jpeg, typeIdentifier: UTType.jpeg.identifier))
    }

    func testPasteboardContainsImageTrueForImagePasteboard() {
        withClearedGeneralPasteboard {
            let view = ImagePasteTextView()
            UIPasteboard.general.image = Self.fixtureImage()

            XCTAssertTrue(view.pasteboardContainsImage())
        }
    }

    func testPasteboardContainsImageFalseForTextPasteboard() {
        withClearedGeneralPasteboard {
            let view = ImagePasteTextView()
            UIPasteboard.general.string = "just text"

            XCTAssertFalse(view.pasteboardContainsImage())
        }
    }

    func testCanPerformActionOffersPasteForImagePasteboard() {
        withClearedGeneralPasteboard {
            let view = ImagePasteTextView()
            view.isEditable = true
            UIPasteboard.general.image = Self.fixtureImage()

            // Regression: UITextView drops "Paste" for an image-only pasteboard, so
            // the long-press edit menu only offered system items like "Autofill".
            // canPerformAction must surface paste: so the existing paste(_:) path
            // becomes reachable from the menu.
            XCTAssertTrue(view.canPerformAction(#selector(UIResponder.paste(_:)), withSender: nil))
        }
    }

    func testShouldOfferImagePasteTrueForImagePasteboard() {
        withClearedGeneralPasteboard {
            let view = ImagePasteTextView()
            view.isEditable = true
            UIPasteboard.general.image = Self.fixtureImage()

            XCTAssertTrue(view.shouldOfferImagePaste())
        }
    }

    func testShouldOfferImagePasteFalseWhenNotEditable() {
        withClearedGeneralPasteboard {
            let view = ImagePasteTextView()
            view.isEditable = false
            UIPasteboard.general.image = Self.fixtureImage()

            // A disabled composer must not offer image paste even with an image on
            // the pasteboard.
            XCTAssertFalse(view.shouldOfferImagePaste())
        }
    }

    func testShouldOfferImagePasteFalseForTextOnlyPasteboard() {
        withClearedGeneralPasteboard {
            let view = ImagePasteTextView()
            view.isEditable = true
            UIPasteboard.general.string = "just text"

            // Text-only content must not be treated as an image paste.
            XCTAssertFalse(view.shouldOfferImagePaste())
        }
    }

    func testPasteSelectorDeliversImageFromPasteboard() async {
        // End-to-end check of the exact path a menu tap now dispatches: the
        // legacy paste(_:) selector reads UIPasteboard.general and fires
        // onPastedImage. This is independent of the canPerformAction gate.
        await withClearedGeneralPasteboard {
            let view = ImagePasteTextView()
            UIPasteboard.general.image = Self.fixtureImage()

            let callback = expectation(description: "paste(_:) delivered image")
            view.onPastedImage = { pastedImage in
                XCTAssertFalse(pastedImage.data.isEmpty)
                XCTAssertEqual(pastedImage.typeIdentifier, UTType.png.identifier)
                callback.fulfill()
            }
            view.onPastedImageError = { message in
                XCTFail("paste(_:) should deliver the image, got: \(message)")
            }

            view.paste(nil as Any?)

            await fulfillment(of: [callback], timeout: 5.0)
        }
    }

    func testProgrammaticTextApplicationDoesNotPublishAsUserEditing() {
        var value = "old"
        var userEditCount = 0
        let view = ComposerPasteTextView(
            text: Binding(get: { value }, set: { value = $0 }),
            isFocused: .constant(false),
            measuredHeight: .constant(44),
            enabled: true,
            onPastedImage: { _ in },
            onPastedImageError: { _ in },
            editorIdentity: UUID(),
            onUserEdit: { userEditCount += 1 }
        )
        let coordinator = ComposerPasteTextView.Coordinator(view)
        coordinator.isApplyingProgrammaticState = true

        let textView = ImagePasteTextView()
        textView.text = "restored"

        coordinator.textViewDidChange(textView)

        XCTAssertEqual(value, "old")
        XCTAssertEqual(
            userEditCount, 0,
            "A programmatic replacement must never claim session ownership"
        )
    }

    /// The ownership signal for the composer-race fix: a genuine user edit
    /// must claim ownership synchronously in the delegate callback, BEFORE
    /// the SwiftUI binding observes the new text.
    func testUserEditInvokesOnUserEditBeforeBindingUpdate() {
        var value = ""
        var events: [String] = []
        let view = ComposerPasteTextView(
            text: Binding(
                get: { value },
                set: { value = $0; events.append("binding") }
            ),
            isFocused: .constant(false),
            measuredHeight: .constant(44),
            enabled: true,
            onPastedImage: { _ in },
            onPastedImageError: { _ in },
            editorIdentity: UUID(),
            onUserEdit: { events.append("onUserEdit") }
        )
        let coordinator = ComposerPasteTextView.Coordinator(view)

        let textView = ImagePasteTextView()
        textView.text = "typed"
        coordinator.textViewDidChange(textView)

        XCTAssertEqual(events, ["onUserEdit", "binding"])
        XCTAssertEqual(value, "typed")
    }

    /// Every genuine mutation claims ownership; the per-generation latch that
    /// collapses repeated claims into one automatic-restoration cancellation
    /// lives in AppState (testComposerUserEditLatchesUntilNextAutomaticWorkGeneration)
    /// and must stay out of the bridge.
    func testRepeatedUserEditsInvokeOnUserEditEachTime() {
        var value = ""
        var userEditCount = 0
        let view = ComposerPasteTextView(
            text: Binding(get: { value }, set: { value = $0 }),
            isFocused: .constant(false),
            measuredHeight: .constant(44),
            enabled: true,
            onPastedImage: { _ in },
            onPastedImageError: { _ in },
            editorIdentity: UUID(),
            onUserEdit: { userEditCount += 1 }
        )
        let coordinator = ComposerPasteTextView.Coordinator(view)
        let textView = ImagePasteTextView()

        textView.text = "a"
        coordinator.textViewDidChange(textView)
        textView.text = "ab"
        coordinator.textViewDidChange(textView)
        textView.text = "a"
        coordinator.textViewDidChange(textView)

        XCTAssertEqual(userEditCount, 3)
        XCTAssertEqual(value, "a")
    }

    /// The `isActive` half of the guard is load-bearing for ownership: a
    /// delegate delivery racing `dismantleUIView`/`deactivate` must not claim.
    func testInactiveCoordinatorDoesNotClaimOwnershipOnUserEdit() {
        var value = ""
        var userEditCount = 0
        let view = ComposerPasteTextView(
            text: Binding(get: { value }, set: { value = $0 }),
            isFocused: .constant(false),
            measuredHeight: .constant(44),
            enabled: true,
            onPastedImage: { _ in },
            onPastedImageError: { _ in },
            editorIdentity: UUID(),
            onUserEdit: { userEditCount += 1 }
        )
        let coordinator = ComposerPasteTextView.Coordinator(view)
        coordinator.isActive = false

        let textView = ImagePasteTextView()
        textView.text = "typed"
        coordinator.textViewDidChange(textView)

        XCTAssertEqual(userEditCount, 0)
        XCTAssertEqual(value, "")
    }

    /// A programmatic replacement that arrives while IME composition is
    /// active is deferred until the composition ends. When it lands, it must
    /// do so without an ownership claim: the replacement is applied through
    /// the programmatic machinery, and no `textViewDidChange` ownership
    /// callback fires for it.
    func testDeferredIMEProgrammaticReplacementDoesNotClaimOwnership() {
        var value = ""
        var userEditCount = 0
        let editorIdentity = UUID()
        let view = ComposerPasteTextView(
            text: Binding(get: { value }, set: { value = $0 }),
            isFocused: .constant(false),
            measuredHeight: .constant(44),
            enabled: true,
            onPastedImage: { _ in },
            onPastedImageError: { _ in },
            editorIdentity: editorIdentity,
            onUserEdit: { userEditCount += 1 }
        )
        let coordinator = ComposerPasteTextView.Coordinator(view)
        let textView = ImagePasteTextView()
        // Establish the editor identity first — production does this on the
        // first updateUIView pass, before any replacement can be deferred.
        coordinator.apply(
            text: "",
            programmaticRevision: 0,
            editorIdentity: editorIdentity,
            to: textView
        )

        // Active IME composition.
        textView.setMarkedText("に", selectedRange: NSRange(location: 0, length: 0))
        XCTAssertNotNil(textView.markedTextRange, "Test fixture requires marked text")

        // The replacement is queued, not applied, and claims nothing.
        coordinator.apply(
            text: "replaced",
            programmaticRevision: 1,
            editorIdentity: editorIdentity,
            to: textView
        )
        XCTAssertNotEqual(textView.text, "replaced")
        XCTAssertEqual(userEditCount, 0)

        // Composition ends without a user edit; the next revision-gated pass
        // lands the deferred replacement through the programmatic path.
        textView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
        coordinator.apply(
            text: "replaced",
            programmaticRevision: 1,
            editorIdentity: editorIdentity,
            to: textView
        )

        XCTAssertEqual(textView.text, "replaced")
        XCTAssertEqual(
            userEditCount, 0,
            "A deferred programmatic replacement must not become a user ownership claim"
        )
    }

    /// The production-realistic commit interleaving: the user accepts the
    /// composition, the delegate fires ONCE for that genuine commit, and the
    /// deferred replacement landing at the end of the same callback (through
    /// the flag-guarded programmatic path) must not claim a second time.
    func testCompositionCommitClaimsOnceWhileDeferredReplacementLands() {
        var value = ""
        var userEditCount = 0
        let editorIdentity = UUID()
        let view = ComposerPasteTextView(
            text: Binding(get: { value }, set: { value = $0 }),
            isFocused: .constant(false),
            measuredHeight: .constant(44),
            enabled: true,
            onPastedImage: { _ in },
            onPastedImageError: { _ in },
            editorIdentity: editorIdentity,
            onUserEdit: { userEditCount += 1 }
        )
        let coordinator = ComposerPasteTextView.Coordinator(view)
        let textView = ImagePasteTextView()
        coordinator.apply(
            text: "",
            programmaticRevision: 0,
            editorIdentity: editorIdentity,
            to: textView
        )

        // Composition active, intentional replacement queued.
        textView.setMarkedText("に", selectedRange: NSRange(location: 0, length: 0))
        coordinator.apply(
            text: "replaced",
            programmaticRevision: 1,
            editorIdentity: editorIdentity,
            to: textView
        )
        XCTAssertEqual(userEditCount, 0)

        // The user accepts the composition: the marked text commits and the
        // delegate delivers the change. The claim fires for the commit; the
        // deferred replacement lands inside the same callback, guarded.
        textView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
        coordinator.textViewDidChange(textView)

        XCTAssertEqual(
            userEditCount, 1,
            "The genuine composition commit claims exactly once"
        )
        XCTAssertEqual(textView.text, "replaced")
        XCTAssertEqual(value, "replaced")
    }

    func testInactiveCoordinatorDoesNotPublishFocusOrMeasuredHeightChanges() {
        var isFocused = false
        var measuredHeight: CGFloat = 44
        let view = ComposerPasteTextView(
            text: .constant(""),
            isFocused: Binding(get: { isFocused }, set: { isFocused = $0 }),
            measuredHeight: Binding(get: { measuredHeight }, set: { measuredHeight = $0 }),
            enabled: true,
            onPastedImage: { _ in },
            onPastedImageError: { _ in },
            editorIdentity: UUID()
        )
        let coordinator = ComposerPasteTextView.Coordinator(view)
        coordinator.isActive = false

        let textView = ImagePasteTextView()

        coordinator.textViewDidBeginEditing(textView)
        coordinator.updateMeasuredHeight(88)
        coordinator.textViewDidEndEditing(textView)

        XCTAssertFalse(isFocused)
        XCTAssertEqual(measuredHeight, 44)
    }

    func testPasteItemProvidersDeliversImageData() async {
        let view = ImagePasteTextView()
        let expectedData = Data([0x89, 0x50, 0x4E, 0x47])
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.png.identifier,
            visibility: .all
        ) { completion in
            completion(expectedData, nil)
            return nil
        }

        let callback = expectation(description: "pasted image callback")
        view.onPastedImage = { pastedImage in
            XCTAssertEqual(pastedImage.data, expectedData)
            XCTAssertEqual(pastedImage.typeIdentifier, UTType.png.identifier)
            callback.fulfill()
        }

        view.paste(itemProviders: [provider])

        await fulfillment(of: [callback], timeout: 5.0)
    }

    func testDroppedFilesOnTheFieldGoToTheComposerAsFiles() async throws {
        let view = ImagePasteTextView()
        let provider = NSItemProvider()
        provider.suggestedName = "report.pdf"
        provider.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { completion in
            completion(Data("%PDF".utf8), nil)
            return nil
        }
        let words = NSItemProvider(object: NSString(string: "dragged words"))
        view.onPastedImage = { _ in XCTFail("A PDF is not an image paste") }

        let callback = expectation(description: "dropped files callback")
        view.onDroppedFiles = { providers in
            XCTAssertEqual(providers.count, 1, "The dragged words go to the text, not the files")
            XCTAssertTrue(providers.first === provider)
            callback.fulfill()
        }
        XCTAssertTrue(view.canPaste([provider]))

        view.paste(itemProviders: [provider, words])

        await fulfillment(of: [callback], timeout: 5.0)
    }

    // Issue 1689: UIKit's own text drop took a picture dropped from Finder
    // and never finished it. Every composer field has one drop
    // interaction, its own.
    func testEveryComposerFieldHasOnlyItsOwnDropInteraction() {
        for view in [ReturnKeyTextView(), ImagePasteTextView()] {
            view.isEditable = true
            view.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.item.identifier])
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
            window.addSubview(view)
            let drops = view.interactions.compactMap { $0 as? UIDropInteraction }
            XCTAssertEqual(drops.count, 1, "\(type(of: view)) keeps one drop interaction")
            XCTAssertTrue(drops.first?.delegate is FieldDropHandler)
            view.removeFromSuperview()
        }
    }

    // Issue 1689, build 250: a file dropped on the field attached, but the
    // chat's "Drop to attach" outline stayed up, since the chat never
    // heard the drag end. The field says when a drag that reached it ends.
    func testAFieldSaysWhenADragThatReachedItEnds() {
        let ended = expectation(forNotification: .attachmentDragEnded, object: nil)
        FieldDropHandler().dragEnded()
        wait(for: [ended], timeout: 1.0)
    }

    // The chat's or room's own drop hands on files and turns down words,
    // links and a locked composer.
    func testTheChatsDropTakesFilesOnlyWhileTheComposerIsOpen() {
        let file = NSItemProvider()
        file.suggestedName = "report.pdf"
        file.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { completion in
            completion(Data("%PDF".utf8), nil)
            return nil
        }
        let words = NSItemProvider(object: NSString(string: "dragged words"))
        var dropped: [NSItemProvider] = []

        XCTAssertFalse(AttachmentDrop.take([words], isEnabled: true) { dropped = $0 })
        XCTAssertTrue(AttachmentDrop.take([file, words], isEnabled: true) { dropped = $0 })
        XCTAssertEqual(dropped.count, 1)
        XCTAssertTrue(dropped.first === file)

        dropped = []
        XCTAssertFalse(AttachmentDrop.take([file], isEnabled: false) { dropped = $0 })
        XCTAssertTrue(dropped.isEmpty)
    }

    func testAFieldTakesFilesOnlyWhenItStagesThemAndWordsWhenEditable() {
        let jpeg = [UTType.jpeg.identifier]
        let words = [UTType.utf8PlainText.identifier]
        let link = [UTType.url.identifier]
        XCTAssertEqual(
            ReturnKeyTextView.fieldDrop(registeredTypeIdentifiers: [jpeg], suggestedNames: ["2T3A8639.JPG"], isEditable: true, takesFiles: true),
            .files
        )
        XCTAssertEqual(
            ReturnKeyTextView.fieldDrop(registeredTypeIdentifiers: [jpeg, words], suggestedNames: ["a.jpg", nil], isEditable: true, takesFiles: false),
            .declined,
            "A room's field or the full editor leaves files to the drop target around it"
        )
        XCTAssertEqual(
            ReturnKeyTextView.fieldDrop(registeredTypeIdentifiers: [words], suggestedNames: ["notes.txt"], isEditable: true, takesFiles: false),
            .declined,
            "A named text file is a file, not words"
        )
        XCTAssertEqual(
            ReturnKeyTextView.fieldDrop(registeredTypeIdentifiers: [words], suggestedNames: [nil], isEditable: true, takesFiles: false),
            .words
        )
        XCTAssertEqual(
            ReturnKeyTextView.fieldDrop(registeredTypeIdentifiers: [link], suggestedNames: ["Example"], isEditable: true, takesFiles: true),
            .words,
            "A link stays a link"
        )
        XCTAssertEqual(
            ReturnKeyTextView.fieldDrop(registeredTypeIdentifiers: [words], suggestedNames: [nil], isEditable: false, takesFiles: true),
            .declined
        )
        XCTAssertEqual(
            ReturnKeyTextView.fieldDrop(registeredTypeIdentifiers: [jpeg], suggestedNames: ["a.jpg"], isEditable: false, takesFiles: true),
            .declined,
            "A locked field takes no files"
        )
        XCTAssertEqual(
            ReturnKeyTextView.fieldDrop(registeredTypeIdentifiers: [[WorkspaceDrag.typeIdentifier] + words], suggestedNames: [nil],
                                        isEditable: true, takesFiles: true),
            .declined,
            "A Folder row is left to the chat or room around the field, never pasted as its path"
        )
    }

    func testAPictureDroppedOnTheChatFieldKeepsThePicturePaste() async {
        let view = ImagePasteTextView()
        let expectedData = Data([0xFF, 0xD8, 0xFF, 0xE0])
        let provider = NSItemProvider()
        provider.suggestedName = "2T3A8639.JPG"
        provider.registerDataRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { completion in
            completion(expectedData, nil)
            return nil
        }
        view.isEditable = true
        view.onDroppedFiles = { _ in }
        let callback = expectation(description: "picture paste")
        view.onPastedImage = { pastedImage in
            XCTAssertEqual(pastedImage.data, expectedData)
            callback.fulfill()
        }
        XCTAssertEqual(view.fieldDrop(for: [provider]), .files)

        view.takeDrop([provider], at: .zero)

        await fulfillment(of: [callback], timeout: 5.0)
    }

    func testFilesDroppedOnTheChatFieldGoToTheComposerAndWordsToTheDraft() async {
        let view = ImagePasteTextView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        view.isEditable = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        let file = NSItemProvider()
        file.suggestedName = "report.pdf"
        file.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { completion in
            completion(Data("%PDF".utf8), nil)
            return nil
        }
        let words = NSItemProvider(object: NSString(string: "dragged words"))
        let staged = expectation(description: "files to the composer")
        view.onDroppedFiles = { providers in
            XCTAssertEqual(providers.count, 1)
            XCTAssertTrue(providers.first === file)
            staged.fulfill()
        }

        view.takeDrop([file, words], at: .zero)

        await fulfillment(of: [staged], timeout: 5.0)
        await waitForText("dragged words", in: view)
    }

    func testWordsDroppedOnARoomFieldGoIntoItsDraft() async {
        let view = ReturnKeyTextView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        view.isEditable = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        let words = NSItemProvider(object: NSString(string: "dropped words"))
        XCTAssertEqual(view.fieldDrop(for: [words]), .words)

        view.takeDrop([words], at: .zero)

        await waitForText("dropped words", in: view)
    }

    func testWordsDraggedWithinAFieldMoveThere() {
        // "one two three": "two " (4...8) dragged to the end and to the start.
        let source = NSRange(location: 4, length: 4)
        XCTAssertEqual(ReturnKeyTextView.wordsMove(source: source, dropOffset: 13, length: 13)?.insertOffset, 9)
        XCTAssertEqual(ReturnKeyTextView.wordsMove(source: source, dropOffset: 0, length: 13)?.insertOffset, 0)
        XCTAssertNil(ReturnKeyTextView.wordsMove(source: source, dropOffset: 6, length: 13), "A drop inside the words leaves them")
        XCTAssertNil(ReturnKeyTextView.wordsMove(source: NSRange(location: 10, length: 8), dropOffset: 0, length: 13))

        let view = ReturnKeyTextView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        view.isEditable = true
        view.text = "one two three"
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        let end = view.caretRect(for: view.endOfDocument).origin
        view.moveDraggedWords(from: source, to: CGPoint(x: end.x + 1, y: end.y + 1))
        XCTAssertEqual(view.text, "one threetwo ")
    }

    func testAFieldsDropMovesItsOwnWordsAndInsertsOthers() async throws {
        let view = ReturnKeyTextView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        view.isEditable = true
        view.text = "one two three"
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        let handler = try XCTUnwrap(
            view.interactions.compactMap { ($0 as? UIDropInteraction)?.delegate as? FieldDropHandler }.first
        )
        let end = view.caretRect(for: view.endOfDocument).origin
        let atEnd = CGPoint(x: end.x + 1, y: end.y + 1)
        let ownDrag = NSObject()
        handler.noteDrag(ownDrag, range: NSRange(location: 4, length: 4))

        handler.perform([NSItemProvider(object: NSString(string: "two "))], local: ownDrag, at: atEnd)
        XCTAssertEqual(view.text, "one threetwo ", "The field's own words move")
        XCTAssertNil(handler.ownWords(local: ownDrag), "A move is done once")

        handler.perform([NSItemProvider(object: NSString(string: "!"))], local: NSObject(), at: atEnd)
        await waitForText("one threetwo !", in: view)
    }

    private func waitForText(_ expected: String, in view: UITextView) async {
        let inserted = expectation(description: "words in the field")
        let deadline = Date().addingTimeInterval(3.0)
        func check() {
            if view.text == expected {
                inserted.fulfill()
            } else if Date() < deadline {
                DispatchQueue.main.async { check() }
            }
        }
        check()
        await fulfillment(of: [inserted], timeout: 4.0)
    }

    func testALongDraggedSelectionStaysWordsInTheField() async {
        await withClearedGeneralPasteboard {
            let view = ImagePasteTextView()
            view.isEditable = true
            let long = String(repeating: "dragged words ", count: 300)
            let offered = expectation(description: "a drop isn't offered as a paste")
            offered.isInverted = true
            view.onLongTextPaste = { _, _ in
                offered.fulfill()
                return .attached
            }

            view.paste(itemProviders: [NSItemProvider(object: NSString(string: long))])

            await fulfillment(of: [offered], timeout: 1.5)
        }
    }

    func testOnlyALongWordsPasteIntoAnEditableFieldIsOfferedAsAnAttachment() {
        let long = String(repeating: "w", count: 3_001)
        var reads = 0
        let read = { () -> String? in
            reads += 1
            return long
        }
        XCTAssertEqual(ReturnKeyTextView.longPastedText(isEditable: true, hasStrings: true, hasImages: false, read: read), long)
        XCTAssertNil(ReturnKeyTextView.longPastedText(isEditable: false, hasStrings: true, hasImages: false, read: read))
        // A picture keeps its own paste.
        XCTAssertNil(ReturnKeyTextView.longPastedText(isEditable: true, hasStrings: true, hasImages: true, read: read))
        XCTAssertNil(ReturnKeyTextView.longPastedText(isEditable: true, hasStrings: false, hasImages: false, read: read))
        XCTAssertEqual(reads, 1, "The clipboard is read only once the rest allows the paste")
        XCTAssertNil(ReturnKeyTextView.longPastedText(isEditable: true, hasStrings: true, hasImages: false) { "short" })
    }

    func testCanPasteAcceptsImageItemProvider() {
        let view = ImagePasteTextView()
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.png.identifier,
            visibility: .all
        ) { completion in
            completion(Data([0x89, 0x50, 0x4E, 0x47]), nil)
            return nil
        }

        XCTAssertEqual(
            view.pasteConfiguration?.acceptableTypeIdentifiers,
            [UTType.text.identifier, UTType.image.identifier, UTType.item.identifier]
        )
        XCTAssertTrue(view.canPaste([provider]))
    }

    func testPasteItemProvidersReportsImageLoadFailure() async {
        let view = ImagePasteTextView()
        let expectedError = NSError(
            domain: "ComposerPasteTextViewTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The image provider failed."]
        )
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.png.identifier,
            visibility: .all
        ) { completion in
            completion(nil, expectedError)
            return nil
        }

        let callback = expectation(description: "pasted image error callback")
        view.onPastedImageError = { message in
            XCTAssertFalse(message.isEmpty)
            callback.fulfill()
        }

        view.paste(itemProviders: [provider])

        await fulfillment(of: [callback], timeout: 5.0)
    }

    func testImageTypesKeepTheProvidersOrder() {
        let ordered = ImagePasteTextView.orderedImageTypeIdentifiers([
            UTType.gif.identifier,
            UTType.tiff.identifier,
            UTType.pdf.identifier,
            UTType.png.identifier,
            UTType.gif.identifier,
            UTType.image.identifier,
            UTType.jpeg.identifier
        ])

        XCTAssertEqual(ordered, [
            UTType.gif.identifier,
            UTType.tiff.identifier,
            UTType.png.identifier,
            UTType.image.identifier,
            UTType.jpeg.identifier
        ])
    }

    /// #4560: a provider that lists a type with no readable data first (as a
    /// copied screenshot can) still pastes from the next image type.
    func testPasteItemProvidersTriesTheNextImageTypeWhenTheFirstHasNoData() async {
        let view = ImagePasteTextView()
        let expectedData = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.png.identifier,
            visibility: .all
        ) { completion in
            completion(nil, NSError(domain: "ComposerPasteTextViewTests", code: 3))
            return nil
        }
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier,
            visibility: .all
        ) { completion in
            completion(expectedData, nil)
            return nil
        }

        let callback = expectation(description: "second image type callback")
        view.onPastedImage = { pastedImage in
            XCTAssertEqual(pastedImage.data, expectedData)
            XCTAssertEqual(pastedImage.typeIdentifier, UTType.jpeg.identifier)
            callback.fulfill()
        }
        view.onPastedImageError = { message in
            XCTFail("The second image type should paste, got: \(message)")
        }

        view.paste(itemProviders: [provider])

        await fulfillment(of: [callback], timeout: 5.0)
    }

    /// #4560: when no image type has data, the banner names the data's own
    /// failure, not the image object's "Could not coerce an item". Two
    /// wordings are the first type's: the handler's own ("Type 4 has no
    /// data.") where NSItemProvider passes it through, and its own error
    /// naming the type ("Cannot load representation of type public.png")
    /// on the iOS 26 simulator.
    func testPasteItemProvidersReportsTheFirstDataErrorWhenEveryTypeFails() async {
        let view = ImagePasteTextView()
        let provider = NSItemProvider()
        for (type, code) in [(UTType.png, 4), (UTType.jpeg, 5)] {
            provider.registerDataRepresentation(
                forTypeIdentifier: type.identifier,
                visibility: .all
            ) { completion in
                completion(nil, NSError(
                    domain: "ComposerPasteTextViewTests",
                    code: code,
                    userInfo: [NSLocalizedDescriptionKey: "Type \(code) has no data."]
                ))
                return nil
            }
        }

        // The image object fails with its own, different error; the data
        // error must still be the one shown.
        provider.registerObject(ofClass: UIImage.self, visibility: .all) { completion in
            completion(nil, NSError(
                domain: "ComposerPasteTextViewTests",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "The image object has no image."]
            ))
            return nil
        }

        let callback = expectation(description: "pasted image error callback")
        view.onPastedImageError = { message in
            // The first type's failure: its own words, or, where
            // NSItemProvider puts its own error in their place (the iOS 26
            // simulator), the one that names its type.
            XCTAssertTrue(
                message.contains("Type 4 has no data.") || message.contains(UTType.png.identifier),
                message
            )
            XCTAssertFalse(message.contains("Type 5 has no data."), message)
            XCTAssertFalse(message.contains(UTType.jpeg.identifier), message)
            XCTAssertFalse(message.contains("The image object has no image."), message)
            callback.fulfill()
        }

        view.paste(itemProviders: [provider])

        await fulfillment(of: [callback], timeout: 5.0)
    }

    /// #4560: a provider whose only type UTType can't resolve as an image
    /// (a copied screenshot may list just `com.apple.uikit.image`) is still
    /// a picture when its data decodes; non-decodable types are skipped.
    func testProviderWithOnlyUnresolvedTypesPastesDataThatDecodes() async {
        let view = ImagePasteTextView()
        let pngData = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: "com.example.conduit.not-bytes",
            visibility: .all
        ) { completion in
            completion(Data("not an image".utf8), nil)
            return nil
        }
        provider.registerDataRepresentation(
            forTypeIdentifier: "com.example.conduit.screenshot",
            visibility: .all
        ) { completion in
            completion(pngData, nil)
            return nil
        }

        let callback = expectation(description: "decoded data pasted")
        view.onPastedImage = { pastedImage in
            XCTAssertFalse(pastedImage.data.isEmpty)
            XCTAssertNotNil(UIImage(data: pastedImage.data))
            XCTAssertEqual(pastedImage.typeIdentifier, UTType.png.identifier)
            callback.fulfill()
        }
        view.onPastedImageError = { message in
            XCTFail("Decodable data should paste, got: \(message)")
        }

        view.loadPastedImage(from: provider, editorIdentity: view.editorIdentity)

        await fulfillment(of: [callback], timeout: 5.0)
    }

    /// A failing PNG data representation next to a UIImage object. The
    /// object writes other image types too (HEIC first on iOS 26, then
    /// JPEG), so the next type in the provider's list delivers it; the
    /// test asserts that outcome (image bytes of an image type), not a
    /// route.
    func testPasteItemProvidersPastesAnImageWhenOneRegisteredDataRepresentationFails() async {
        let view = ImagePasteTextView()
        let expectedImage = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { rendererContext in
            UIColor.systemOrange.setFill()
            rendererContext.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.png.identifier,
            visibility: .all
        ) { completion in
            completion(nil, NSError(domain: "ComposerPasteTextViewTests", code: 2))
            return nil
        }
        provider.registerObject(ofClass: UIImage.self, visibility: .all) { completion in
            completion(expectedImage, nil)
            return nil
        }

        let callback = expectation(description: "image callback")
        view.onPastedImage = { pastedImage in
            XCTAssertNotNil(UIImage(data: pastedImage.data))
            XCTAssertTrue(
                UTType(pastedImage.typeIdentifier)?.conforms(to: .image) == true,
                pastedImage.typeIdentifier
            )
            callback.fulfill()
        }
        view.onPastedImageError = { message in
            XCTFail("A later type or the image object should paste, got: \(message)")
        }

        view.paste(itemProviders: [provider])

        await fulfillment(of: [callback], timeout: 5.0)
    }

    /// A provider that holds only a UIImage object (no data representation
    /// of its own) pastes it.
    func testPasteItemProvidersPastesAProviderThatHoldsOnlyAUIImageObject() async {
        let view = ImagePasteTextView()
        let expectedImage = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { rendererContext in
            UIColor.systemOrange.setFill()
            rendererContext.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let provider = NSItemProvider()
        provider.registerObject(ofClass: UIImage.self, visibility: .all) { completion in
            completion(expectedImage, nil)
            return nil
        }

        let callback = expectation(description: "object-only image callback")
        view.onPastedImage = { pastedImage in
            XCTAssertNotNil(UIImage(data: pastedImage.data))
            callback.fulfill()
        }
        view.onPastedImageError = { message in
            XCTFail("The image object should paste, got: \(message)")
        }

        view.paste(itemProviders: [provider])

        await fulfillment(of: [callback], timeout: 5.0)
    }

    func testPasteItemProvidersFallsBackToTextViewForText() async {
        let view = ImagePasteTextView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        view.isEditable = true
        view.becomeFirstResponder()

        let provider = NSItemProvider(object: NSString(string: "pasted text"))
        view.paste(itemProviders: [provider])

        let textInserted = expectation(description: "text pasted")
        let deadline = Date().addingTimeInterval(1.0)
        func checkText() {
            if view.text == "pasted text" {
                textInserted.fulfill()
            } else if Date() < deadline {
                DispatchQueue.main.async { checkText() }
            }
        }
        checkText()

        await fulfillment(of: [textInserted], timeout: 1.0)
    }

    func testPasteItemProvidersPreservesJPEGTypeIdentifier() async {
        let view = ImagePasteTextView()
        let expectedData = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier,
            visibility: .all
        ) { completion in
            completion(expectedData, nil)
            return nil
        }

        let callback = expectation(description: "pasted JPEG callback")
        view.onPastedImage = { pastedImage in
            XCTAssertEqual(pastedImage.data, expectedData)
            XCTAssertEqual(pastedImage.typeIdentifier, UTType.jpeg.identifier)
            callback.fulfill()
        }

        view.paste(itemProviders: [provider])

        await fulfillment(of: [callback], timeout: 5.0)
    }

    func testPasteItemProvidersNormalizesGenericJPEGToPNG() async {
        let view = ImagePasteTextView()
        let sourceImage = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { rendererContext in
            UIColor.systemOrange.setFill()
            rendererContext.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        guard let expectedJPEGData = sourceImage.jpegData(compressionQuality: 1) else {
            XCTFail("Could not create JPEG fixture")
            return
        }

        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.image.identifier,
            visibility: .all
        ) { completion in
            completion(expectedJPEGData, nil)
            return nil
        }

        let callback = expectation(description: "normalized generic image callback")
        view.onPastedImage = { pastedImage in
            XCTAssertNotEqual(pastedImage.data, expectedJPEGData)
            XCTAssertEqual(pastedImage.typeIdentifier, UTType.png.identifier)
            XCTAssertTrue(pastedImage.data.starts(with: Data([0x89, 0x50, 0x4E, 0x47])))
            XCTAssertNotNil(UIImage(data: pastedImage.data))

            let metadata = ComposerBar.pastedImageAttachmentMetadata(
                for: pastedImage.typeIdentifier
            )
            XCTAssertEqual(metadata.name, "pasted-image.png")
            XCTAssertEqual(metadata.mimeType, "image/png")
            callback.fulfill()
        }
        view.onPastedImageError = { message in
            XCTFail("Generic JPEG should normalize successfully, got: \(message)")
        }

        view.paste(itemProviders: [provider])

        await fulfillment(of: [callback], timeout: 5.0)
    }

    func testPasteItemProvidersNormalizesGenericHEICToPNG() async throws {
        let sourceImage = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { rendererContext in
            UIColor.systemOrange.setFill()
            rendererContext.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        guard let expectedHEICData = encodedImageData(sourceImage, type: .heic) else {
            throw XCTSkip("HEIC encoding is unavailable in this test runtime")
        }

        let view = ImagePasteTextView()
        let provider = NSItemProvider()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.image.identifier,
            visibility: .all
        ) { completion in
            completion(expectedHEICData, nil)
            return nil
        }

        let callback = expectation(description: "normalized generic HEIC callback")
        view.onPastedImage = { pastedImage in
            XCTAssertNotEqual(pastedImage.data, expectedHEICData)
            XCTAssertEqual(pastedImage.typeIdentifier, UTType.png.identifier)
            XCTAssertTrue(pastedImage.data.starts(with: Data([0x89, 0x50, 0x4E, 0x47])))
            XCTAssertNotNil(UIImage(data: pastedImage.data))
            callback.fulfill()
        }
        view.onPastedImageError = { message in
            XCTFail("Generic HEIC should normalize successfully, got: \(message)")
        }

        view.paste(itemProviders: [provider])

        await fulfillment(of: [callback], timeout: 5.0)
    }

    func testPastedImageAttachmentMetadataUsesImageType() {
        let metadata = ComposerBar.pastedImageAttachmentMetadata(for: UTType.jpeg.identifier)

        XCTAssertEqual(metadata.name, "pasted-image.jpeg")
        XCTAssertEqual(metadata.mimeType, "image/jpeg")
    }

    func testPastedImageErrorMessageIsVisibleComposerCopy() {
        XCTAssertEqual(
            ComposerBar.pastedImageErrorMessage("The image provider failed."),
            "Could not paste image: The image provider failed."
        )
    }

    /// A field a send rebuilt with focus (a Mac, an iPad's keyboard) is
    /// updated before it's in the window; it takes focus as it arrives, and
    /// one that no longer wants it doesn't (#1527). The binding's half,
    /// `updateUIView` passing `isFocused` on, needs a SwiftUI Context no test
    /// can build, so a device check covers it (the entry's Open gaps).
    func testARebuiltFieldTakesFocusOnlyWhenItWantsItAsItReachesTheWindow() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // Asked for out of the window: taken on arrival.
        let wanted = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        wanted.isEditable = true
        wanted.setFocusIntent(true)
        settleFocus()
        XCTAssertFalse(wanted.isFirstResponder)
        window.addSubview(wanted)
        settleFocus()
        XCTAssertTrue(wanted.isFirstResponder)
        wanted.setFocusIntent(false)
        settleFocus()
        XCTAssertFalse(wanted.isFirstResponder)
        wanted.removeFromSuperview()

        // Asked for, then given up before arriving: not taken.
        let dropped = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        dropped.isEditable = true
        dropped.setFocusIntent(true)
        dropped.setFocusIntent(false)
        window.addSubview(dropped)
        settleFocus()
        XCTAssertFalse(dropped.isFirstResponder)
    }

    /// Issue 1781: a focus change asked for during a SwiftUI update is made
    /// after it, never inside it (resigning there re-entered the view graph
    /// and froze the app), and asks made before it runs come to the last.
    func testFocusChangesWaitUntilAfterTheUpdateThatAskedAndTheLastAskWins() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let field = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        field.isEditable = true
        window.addSubview(field)

        field.setFocusIntent(true)
        XCTAssertFalse(field.isFirstResponder, "taken inside the asking update")
        settleFocus()
        XCTAssertTrue(field.isFirstResponder)

        field.setFocusIntent(false)
        XCTAssertTrue(field.isFirstResponder, "let go inside the asking update")
        settleFocus()
        XCTAssertFalse(field.isFirstResponder)

        // Taken and given up in one update: nothing changes.
        field.setFocusIntent(true)
        field.setFocusIntent(false)
        settleFocus()
        XCTAssertFalse(field.isFirstResponder)

        // A group room's field and the full editor share the rule.
        let editor = ReturnKeyTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        editor.isEditable = true
        window.addSubview(editor)
        editor.setFocusIntent(true)
        XCTAssertFalse(editor.isFirstResponder)
        settleFocus()
        XCTAssertTrue(editor.isFirstResponder)
        editor.setFocusIntent(false)
        settleFocus()
        XCTAssertFalse(editor.isFirstResponder)
    }

    /// Issue 2208: on a Mac a send keeps the field focused, and a sync or
    /// reconnect once the reply came turned typing off, which ended the
    /// editing and let go of focus for good. Off under focus, the field
    /// keeps the composer's wish (after the asking update, issue 1781) and
    /// takes focus back once typing is on again; not when another field
    /// took focus meanwhile.
    func testAFieldTurnedOffUnderFocusTakesItBackOnceOnUnlessAnotherFieldTookIt() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var isFocused = false
        let view = ComposerPasteTextView(
            text: .constant(""),
            isFocused: Binding(get: { isFocused }, set: { isFocused = $0 }),
            measuredHeight: .constant(44),
            enabled: true,
            onPastedImage: { _ in },
            onPastedImageError: { _ in },
            editorIdentity: UUID()
        )
        let coordinator = ComposerPasteTextView.Coordinator(view)
        let field = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        field.delegate = coordinator
        field.onFocusTakenWhileOff = { isFocused = false }
        field.isEditable = true
        window.addSubview(field)
        field.setFocusIntent(true)
        settleFocus()
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertTrue(isFocused)

        // Off: after the asking update, and the composer still wants focus.
        field.setTyping(false)
        XCTAssertTrue(field.isEditable, "turned off inside the asking update")
        settleFocus()
        XCTAssertFalse(field.isEditable)
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertTrue(isFocused, "typing off isn't the user leaving the field")

        // On again: focus comes back.
        field.setTyping(true)
        settleFocus()
        XCTAssertTrue(field.isFirstResponder)

        // Off, then another field takes focus: on again, it stays there.
        field.setTyping(false)
        settleFocus()
        let other = UITextField(frame: CGRect(x: 0, y: 60, width: 320, height: 44))
        window.addSubview(other)
        XCTAssertTrue(other.becomeFirstResponder())
        XCTAssertFalse(isFocused)
        field.setTyping(true)
        settleFocus()
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertTrue(other.isFirstResponder)

        // Leaving a field that's on is still the focus going.
        field.setFocusIntent(true)
        settleFocus()
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertTrue(isFocused)
        _ = field.resignFirstResponder()
        XCTAssertFalse(isFocused)

        // Off, then the keyboard is put away (a tap on the transcript):
        // on again, the field stays unfocused.
        field.setFocusIntent(true)
        settleFocus()
        XCTAssertTrue(isFocused)
        field.setTyping(false)
        settleFocus()
        ReturnKeyTextView.putAwayFocus()
        XCTAssertFalse(isFocused)
        field.setTyping(true)
        settleFocus()
        XCTAssertFalse(field.isFirstResponder)

        // On again with the restore still queued, then the keyboard is put
        // away: the queued restore doesn't take focus back.
        field.setFocusIntent(true)
        settleFocus()
        field.setTyping(false)
        settleFocus()
        field.setTyping(true)
        ReturnKeyTextView.putAwayFocus()
        XCTAssertFalse(isFocused)
        settleFocus()
        XCTAssertFalse(field.isFirstResponder)

        // On again with the restore still queued, then another field takes
        // focus: the queued restore leaves it there.
        field.setFocusIntent(true)
        settleFocus()
        field.setTyping(false)
        settleFocus()
        field.setTyping(true)
        XCTAssertTrue(other.becomeFirstResponder())
        XCTAssertFalse(isFocused)
        settleFocus()
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertTrue(other.isFirstResponder)
    }

    /// The black screen after a Face ID sign-in (iPhone 13 Pro, iOS
    /// 26.5.2): the composer comes up off while the dashboard connects,
    /// and turning typing on or off inside the SwiftUI update made UIKit
    /// resign the field, focused or not, which re-entered the view graph
    /// until iOS killed the app (watchdog stacks through
    /// `ComposerPasteTextView.updateUIView` → `setTyping` →
    /// `resignFirstResponder`, builds 296-300). In a window, either way,
    /// the change waits until just after the asking update; out of one it
    /// applies at once, so a field starts as asked.
    func testTypingChangesInAWindowWaitUntilAfterTheAskingUpdate() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let field = ImagePasteTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 44))

        // Out of a window: at once.
        field.setTyping(false)
        XCTAssertFalse(field.isEditable, "a field not yet shown starts as asked")
        field.setTyping(true)
        XCTAssertTrue(field.isEditable)

        // In a window and not focused, off: after the update.
        window.addSubview(field)
        XCTAssertFalse(field.isFirstResponder)
        field.setTyping(false)
        XCTAssertTrue(field.isEditable, "turned off inside the asking update")
        settleFocus()
        XCTAssertFalse(field.isEditable)

        // On: after the update too.
        field.setTyping(true)
        XCTAssertFalse(field.isEditable, "turned on inside the asking update")
        settleFocus()
        XCTAssertTrue(field.isEditable)

        // Several asks before it runs come to the last one.
        field.setTyping(false)
        field.setTyping(true)
        field.setTyping(false)
        XCTAssertTrue(field.isEditable)
        settleFocus()
        XCTAssertFalse(field.isEditable)
        field.setTyping(true)
        field.setTyping(false)
        settleFocus()
        XCTAssertFalse(field.isEditable, "back to where it was: nothing changes")

        // A group room's field and the full editor share the rule.
        let editor = ReturnKeyTextView(frame: CGRect(x: 0, y: 60, width: 320, height: 44))
        editor.setTyping(false)
        XCTAssertFalse(editor.isEditable)
        window.addSubview(editor)
        editor.setTyping(true)
        XCTAssertFalse(editor.isEditable, "turned on inside the asking update")
        settleFocus()
        XCTAssertTrue(editor.isEditable)
        editor.setTyping(false)
        XCTAssertTrue(editor.isEditable, "turned off inside the asking update")
        settleFocus()
        XCTAssertFalse(editor.isEditable)
    }

    /// Lets the focus change queued after an update run.
    /// Lets the field's focus and typing changes run: they hop to the main
    /// queue just after the asking update, and a hop may queue another. A
    /// fixed 50 ms spin wasn't enough on a stalled runner: when the main
    /// thread was held for 9 s inside the spin, `run(until:)` returned past
    /// its date before the queued hop ran (Nightly 2026-11-20). Markers
    /// queued behind the hops run only once they have, however slow the
    /// runner, then the old short settle lets UIKit's own follow-ups land.
    private func settleFocus() {
        final class Marker { var ran = false }
        for _ in 0..<2 {
            let marker = Marker()
            DispatchQueue.main.async { marker.ran = true }
            let deadline = Date().addingTimeInterval(30)
            while !marker.ran, Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// Clears the general pasteboard, runs `body`, then clears it again.
    /// Scoped to the tests that actually write to UIPasteboard.general so
    /// every other test in this suite stays off the global pasteboard service
    /// entirely. Deliberately performs NO read of `items`: materializing
    /// existing clipboard content is what wedges CI simulators, while clears
    /// and writes stay safe. The trailing clear also keeps image payloads from
    /// leaking into later suites.
    private func withClearedGeneralPasteboard(_ body: () throws -> Void) rethrows {
        let pasteboard = UIPasteboard.general
        pasteboard.items = []
        defer { pasteboard.items = [] }
        try body()
    }

    /// Async counterpart for tests that await while their mutated pasteboard
    /// content is live (e.g. waiting on a paste callback expectation).
    private func withClearedGeneralPasteboard(_ body: () async throws -> Void) async rethrows {
        let pasteboard = UIPasteboard.general
        pasteboard.items = []
        defer { pasteboard.items = [] }
        try await body()
    }

    private static func fixtureImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
    }

    private func encodedImageData(_ image: UIImage, type: UTType) -> Data? {
        guard let cgImage = image.cgImage else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            type.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
