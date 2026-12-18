import SwiftUI

/// A Markdown file's editor, in Artifacts and in the Folder: the code
/// editor with a formatting bar over it and a live preview (desktop#2066,
/// carried in desktop#2090, which the desktop's `DocumentEditor` draws). The
/// file stays Markdown: the buttons only add its marks around the selection.
/// On a wide window the preview sits beside the editor, on by default; on a
/// phone it takes the editor's place while it's on, so Live Preview is a
/// look at the draft, then back to typing.
struct MarkdownDocumentEditor: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Binding var text: String
    /// Bumped to show the find bar.
    var findRequest = 0

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var formatting = MarkdownEditingController()
    /// The person's own choice; until then, on where there's room for both.
    @State private var previewChoice: Bool?
    /// The draft the preview draws, caught up once typing pauses, so a link
    /// or a picture half typed isn't fetched at every key.
    @State private var previewText: String

    init(text: Binding<String>, findRequest: Int = 0) {
        _text = text
        self.findRequest = findRequest
        _previewText = State(initialValue: text.wrappedValue)
    }

    private var sideBySide: Bool { horizontalSizeClass == .regular }
    private var showsPreview: Bool { previewChoice ?? sideBySide }
    /// On a phone the preview covers the editor, so the buttons wait.
    private var covered: Bool { showsPreview && !sideBySide }

    var body: some View {
        VStack(spacing: 0) {
            formatBar
            Divider()
            // One place for the editor whatever the preview does, so its
            // text view (selection, Undo) is never made again: on a wide
            // window the preview comes in beside it, on a phone over it.
            HStack(spacing: 0) {
                editor
                    .opacity(covered ? 0 : 1)
                    .allowsHitTesting(!covered)
                    .accessibilityHidden(covered)
                    .overlay {
                        if covered { preview.background(Color(.systemBackground)) }
                    }
                if sideBySide && showsPreview {
                    Divider()
                    preview
                }
            }
        }
        // Find searches the source, so it shows the source.
        .onChange(of: findRequest) {
            if covered { previewChoice = false }
        }
        // A window narrowed under the preview (rotation, Split View) hides
        // the source: the keyboard goes with it, as the eye button does.
        .onChange(of: covered) { _, isCovered in
            if isCovered { formatting.endEditing() }
        }
        .onChange(of: showsPreview) { _, shown in
            if shown { previewText = text }
        }
        .task(id: text) {
            guard showsPreview, previewText != text else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            previewText = text
        }
    }

    private var editor: some View {
        WorkspaceCodeEditor(text: $text, language: "markdown", findRequest: findRequest, formatting: formatting)
    }

    private var preview: some View {
        ScrollView {
            // No `MEDIA:` lookups in a draft: its paths stay text, as in a
            // message the person sent.
            MarkdownText(source: previewText, keepsLineBreaks: false)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
        .accessibilityLabel(AppLocalization.string("Live Preview", table: .chat))
    }

    private var formatBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                Group {
                    button(.heading, AppLocalization.string("Heading", table: .chat), "textformat.size")
                    button(.bold, AppLocalization.string("Bold", table: .chat), "bold", shortcut: "b")
                    button(.italic, AppLocalization.string("Italic", table: .chat), "italic", shortcut: "i")
                    button(.link, AppLocalization.string("Link", table: .chat), "link")
                    button(.list, AppLocalization.string("Bulleted List", table: .chat), "list.bullet")
                    button(.table, AppLocalization.string("Table", table: .chat), "tablecells")
                }
                .disabled(covered)
                Divider().frame(height: 22).padding(.horizontal, 4)
                Button {
                    let on = !showsPreview
                    if on {
                        previewText = text
                        if !sideBySide { formatting.endEditing() }
                    }
                    previewChoice = on
                } label: {
                    Image(systemName: showsPreview ? "eye.fill" : "eye")
                        .frame(minWidth: 36, minHeight: 36)
                }
                .accessibilityLabel(AppLocalization.string("Live Preview", table: .chat))
                .accessibilityAddTraits(showsPreview ? .isSelected : [])
                .macTooltip(AppLocalization.string("Live Preview", table: .chat))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AppLocalization.string("Formatting", table: .chat))
    }

    private func button(_ format: MarkdownFormat, _ label: String, _ symbol: String,
                        shortcut: KeyEquivalent? = nil) -> some View {
        Button {
            formatting.apply(format)
        } label: {
            Image(systemName: symbol)
                .frame(minWidth: 36, minHeight: 36)
        }
        .accessibilityLabel(label)
        .macTooltip(label)
        .modifier(FormatShortcut(key: shortcut))
    }
}

private struct FormatShortcut: ViewModifier {
    let key: KeyEquivalent?

    func body(content: Content) -> some View {
        if let key {
            content.keyboardShortcut(key, modifiers: .command)
        } else {
            content
        }
    }
}
