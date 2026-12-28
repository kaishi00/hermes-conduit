//
//  TypedTextSizeTests.swift
//  ConduitTests
//
//  The words being typed and the ones waiting in the queue are the size of
//  the sent ones: Chat text size, on top of Dynamic Type (desktop issue
//  2528). They used to keep their size while the messages above them grew.
//

import SwiftUI
import UIKit
import XCTest
@testable import Conduit

@MainActor
final class TypedTextSizeTests: XCTestCase {
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: ChatTypography.preferenceKey)
    }

    override func tearDown() async throws {
        windows.forEach { $0.isHidden = true; $0.rootViewController = nil }
        windows = []
        UserDefaults.standard.removeObject(forKey: ChatTypography.preferenceKey)
    }

    // MARK: - The font

    func testTypedWordsAreTheSizeOfSentOnesAtEverySizeAndTextSize() {
        let categories: [ContentSizeCategory] = [.extraSmall, .large, .extraExtraExtraLarge, .accessibilityMedium, .accessibilityExtraExtraExtraLarge]
        for category in categories {
            let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(category))
            for size in ChatTextSize.allCases {
                let sent = ChatTypography.font(for: .body, chatSize: size, compatibleWith: traits)
                let typed = ChatTypography.typedFont(.body, in: category, from: nil, chatSize: size)
                XCTAssertEqual(typed.pointSize, sent.pointSize, accuracy: 0.001, "\(size) at \(category)")
            }
        }
    }

    func testTheDefaultSizeKeepsTheFontsAsTheyWere() {
        for category in [ContentSizeCategory.small, .large, .accessibilityLarge] {
            XCTAssertEqual(
                ChatTypography.typedFont(.body, in: category, from: nil, chatSize: .default),
                UIFont.preferredFont(forTextStyle: .body, in: category, from: nil)
            )
        }
    }

    // MARK: - The chat composer

    private final class Size: ObservableObject {
        @Published var chat: ChatTextAppearance = .default
        @Published var category: ContentSizeCategory = .large
    }

    private struct Sized<Content: View>: View {
        @ObservedObject var size: Size
        @ViewBuilder let content: () -> Content

        var body: some View {
            content()
                .environment(\.chatTextSize, size.chat)
                .environment(\.sizeCategory, size.category)
        }
    }

    private func mount<Content: View>(_ view: Content, width: CGFloat = 393, height: CGFloat = 600) -> UIView {
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = frame
        } else {
            window = UIWindow(frame: frame)
        }
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        return host.view
    }

    private func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    private func body(_ size: ChatTextSize, _ category: ContentSizeCategory = .large) -> CGFloat {
        UIFont.preferredFont(forTextStyle: .body, in: category, from: nil).pointSize * size.scale
    }

    private func isAt(_ points: CGFloat, _ field: UITextView?) -> Bool {
        abs((field?.font?.pointSize ?? 0) - points) < 0.01
    }

    /// The setting moves with a draft and a selection in the field: both
    /// stay, the words grow and come back, and Dynamic Type still applies.
    func testAnOpenComposerFollowsTheSettingAndKeepsItsDraftAndSelection() throws {
        var draft = "A draft long enough to take more than one line of the message box when it is large."
        let words = draft
        var height: CGFloat = 0
        let size = Size()
        let view = mount(Sized(size: size) {
            ComposerPasteTextView(
                text: Binding(get: { draft }, set: { draft = $0 }),
                isFocused: .constant(false),
                measuredHeight: Binding(get: { height }, set: { height = $0 }),
                enabled: true,
                onPastedImage: { _ in },
                onPastedImageError: { _ in },
                editorIdentity: UUID()
            )
        })
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { self.find(ImagePasteTextView.self, in: view)?.text == words })
        let field = try XCTUnwrap(find(ImagePasteTextView.self, in: view))
        XCTAssertTrue(isAt(body(.default), field))
        field.selectedRange = NSRange(location: 2, length: 5)
        let resting = field.minimumReportedHeight

        for step in [ChatTextSize.largest, .smallest, .larger, .default] {
            size.chat = ChatTextAppearance(size: step)
            XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { self.isAt(self.body(step), field) }, "\(step)")
            XCTAssertTrue(find(ImagePasteTextView.self, in: view) === field, "the field is the same one")
            XCTAssertEqual(field.text, words)
            XCTAssertEqual(draft, words)
            XCTAssertEqual(field.selectedRange, NSRange(location: 2, length: 5))
        }
        XCTAssertEqual(field.minimumReportedHeight, resting, "one line is as tall as it was")

        size.chat = ChatTextAppearance(size: .largest)
        size.category = .accessibilityExtraLarge
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { self.isAt(self.body(.largest, .accessibilityExtraLarge), field) })
        XCTAssertGreaterThanOrEqual(field.minimumReportedHeight, field.font?.lineHeight ?? 0, "a line of it isn't cut off")
        XCTAssertGreaterThanOrEqual(field.maximumReportedHeight, field.minimumReportedHeight)
    }

    /// A group room's field, the full editor's and a guest's.
    func testARoomsFieldFollowsTheSettingAndTakesNoMoreOfTheScreen() throws {
        var draft = (1...30).map { "Line \($0)" }.joined(separator: "\n")
        let words = draft
        let size = Size()
        let view = mount(Sized(size: size) {
            VStack {
                ReturnKeyTextEditor(
                    text: Binding(get: { draft }, set: { draft = $0 }),
                    isFocused: .constant(false),
                    accessibilityLabel: "Message the room",
                    maxLines: 6,
                    canSubmitFromReturn: false,
                    onSubmitFromReturn: { false }
                )
                Spacer(minLength: 0)
            }
        })
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { self.find(ReturnKeyTextView.self, in: view)?.text == words })
        let field = try XCTUnwrap(find(ReturnKeyTextView.self, in: view))
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { field.bounds.height > 0 && self.isAt(self.body(.default), field) })
        let cap = field.bounds.height

        size.chat = ChatTextAppearance(size: .largest)
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { self.isAt(self.body(.largest), field) })
        XCTAssertLessThanOrEqual(field.bounds.height, cap + 2, "it holds fewer lines")
        XCTAssertTrue(field.isScrollEnabled)
        XCTAssertEqual(field.text, words)

        size.chat = .default
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { self.isAt(self.body(.default), field) && abs(field.bounds.height - cap) < 1 })
    }

    // MARK: - The queue

    private func rowHeight(_ size: Size) -> CGFloat {
        let host = UIHostingController(rootView: Sized(size: size) {
            Text(verbatim: "Waiting").typedTextFont(.subheadline, default: .subheadline)
        })
        return host.sizeThatFits(in: CGSize(width: 393, height: 1000)).height
    }

    func testQueuedWordsFollowTheSettingAndAreAsTheyWereAtTheDefault() {
        let size = Size()
        let plain = UIHostingController(rootView: Text(verbatim: "Waiting").scaledFont(.subheadline))
            .sizeThatFits(in: CGSize(width: 393, height: 1000)).height
        XCTAssertEqual(rowHeight(size), plain, accuracy: 0.5)
        size.chat = ChatTextAppearance(size: .largest)
        XCTAssertGreaterThan(rowHeight(size), plain)
        size.chat = ChatTextAppearance(size: .smallest)
        XCTAssertLessThan(rowHeight(size), plain)
    }

    /// A quote's comment grows with the setting in its field, so it must in
    /// the sent card too.
    func testASentQuotesCommentFollowsTheSetting() {
        let size = Size()
        func height(comment: String) -> CGFloat {
            UIHostingController(rootView: Sized(size: size) {
                QuotedPartsCards(parts: [QuotedPartsEnvelope.Part(quote: "Quoted", comment: comment)])
            }).sizeThatFits(in: CGSize(width: 300, height: 2000)).height
        }
        // The card's own height out of it: only the comment's words count.
        func words() -> CGFloat { height(comment: "One\nTwo\nThree\nFour") - height(comment: "One") }
        let plain = words()
        let three = UIHostingController(rootView: Text(verbatim: "One\nTwo\nThree\nFour").scaledFont(.subheadline))
            .sizeThatFits(in: CGSize(width: 300, height: 2000)).height
            - UIHostingController(rootView: Text(verbatim: "One").scaledFont(.subheadline))
            .sizeThatFits(in: CGSize(width: 300, height: 2000)).height
        XCTAssertEqual(plain, three, accuracy: 1)
        size.chat = ChatTextAppearance(size: .largest)
        XCTAssertGreaterThan(words(), plain * 1.1)
        size.chat = .default
        XCTAssertEqual(words(), plain, accuracy: 1)
    }

    // MARK: - Chats drawn outside the chat screen

    /// The pane beside a chat, a chat window, the Work panel and Studio's
    /// Room share a view the setting never reached: its sent messages kept
    /// their size too.
    func testAChatBesideAnotherFollowsTheSettingWhileOpen() throws {
        let defaults = makeScratchDefaults("TypedTextSizeTests")
        let dashboard = SavedDashboard(id: UUID(), label: "Test", normalizedURL: "https://test.example")
        let state = AppState(
            defaults: defaults,
            loadSavedConnection: false,
            dashboardRegistry: SavedDashboardRegistry(activeDashboardID: dashboard.id, dashboards: [dashboard]),
            sessionPresentationCache: SessionPresentationCache(defaults: defaults)
        )
        let chat = BackgroundChat(
            sessionIDs: ["stored-1"], durableSessionID: "stored-1", title: "Beside",
            dashboardID: dashboard.id, profile: state.activeProfile, isBotChat: false,
            rows: [ChatMessage(id: "a1", role: .assistant, content: "A settled answer.", timestamp: "1")],
            streamingText: ""
        )
        let view = mount(V2BesideChatPane(chat: chat, windowKey: nil).environmentObject(state), width: 420, height: 700)
        func field() -> ImagePasteTextView? { find(ImagePasteTextView.self, in: view) }
        func answer() -> CGFloat { all(SelectableTextViewHostView.self, in: view).first { $0.displayedText.contains("A settled answer") }?.bounds.height ?? 0 }

        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { field() != nil && answer() > 0 })
        let typed = try XCTUnwrap(field()?.font?.pointSize)
        let sent = answer()

        UserDefaults.standard.set(ChatTextSize.largest.rawValue, forKey: ChatTypography.preferenceKey)
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { self.isAt(typed * ChatTextSize.largest.scale, field()) && answer() > sent })

        UserDefaults.standard.removeObject(forKey: ChatTypography.preferenceKey)
        XCTAssertTrue(PerformanceFixtureWait.eventually(pumpingLayoutOf: view) { self.isAt(typed, field()) && abs(answer() - sent) < 0.5 })
    }

    private func all<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }
}
