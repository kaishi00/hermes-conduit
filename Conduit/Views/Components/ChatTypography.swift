//
//  ChatTypography.swift
//  Conduit
//
//  Central authority for transcript-content typography (issue #85).
//
//  The chat text-size and text-style preferences are presentation settings
//  backed by UserDefaults via @AppStorage (the same pattern as
//  ComposerReturnKey). They stay on the device unless Settings > Sync
//  across devices shares them through the Conduit plugin
//  (AppState+SyncedPreferences); they never reach Hermes's own profile or
//  gateway configuration.
//
//  The selected size is a FIRST-CLASS rendering input that AUGMENTS — never
//  replaces — iOS Dynamic Type: every transcript font resolves as
//
//      system Dynamic Type size × Conduit chat text scale
//
//  so `Default` renders byte-identically to the pre-feature transcript at
//  the user's current system text size, and accessibility text sizing keeps
//  working at every position. All five values stay monotonically ordered
//  and preserve the visual hierarchy (headings above body above captions;
//  code stays monospaced) because the scale multiplies already-hierarchical
//  Dynamic Type fonts.
//
//  Only readable message/transcript content resolves fonts through this
//  type, with the words the user types and the ones waiting in the queue
//  (`typedFont`, issue desktop 2528). Interface chrome — timestamps, identity labels, copy/branch/
//  read-aloud buttons, navigation, Settings, composer controls, selection
//  chrome, tool/status cards — keeps its existing typography. (A wide
//  window's chat column steps both up together: chrome through Dynamic
//  Type, transcript text by `ChatTextAppearance.widthScale`, which
//  multiplies point sizes, so it grows on a Mac too, where Dynamic Type
//  sizes appear not to change an iPad app's text.)
//
//  Mermaid diagrams render inside WKWebView with their own HTML/CSS and scale
//  to their width; formulas drawn in a message follow the chat body size.
//  The surrounding source cards DO use this typography (see
//  MarkupBlock/MarkupPreviewSheet/GuardedSourceCard).
//

import SwiftUI
import UIKit

/// The stepped chat text-size preference. The enum POSITION (raw value) is
/// what persists — the scale factors live in `ChatTypography` so they can be
/// tuned later without migrating stored preferences.
enum ChatTextSize: Int, CaseIterable, Equatable {
    case smallest = 0
    case smaller
    case `default`
    case larger
    case largest

    /// Relative scale applied on top of the current system Dynamic Type size.
    var scale: CGFloat {
        switch self {
        case .smallest: 0.85
        case .smaller: 0.925
        case .default: 1.00
        case .larger: 1.125
        case .largest: 1.25
        }
    }

    /// Human-readable name, used by the Settings slider's accessibility value.
    var displayName: String {
        switch self {
        case .smallest: AppLocalization.string("Smallest", table: .chat)
        case .smaller: AppLocalization.string("Smaller", table: .chat)
        case .default: AppLocalization.string("Default")
        case .larger: AppLocalization.string("Larger", table: .chat)
        case .largest: AppLocalization.string("Largest", table: .chat)
        }
    }

    /// Stable identity for typography-sensitive caches (render cache, table
    /// measurement, flow-chunk memos, code-slice identity). A different
    /// position MUST produce a different identity so no cache can serve
    /// attributed output laid out at another size.
    var cacheIdentity: String { String(rawValue) }
}

/// The chat text style preference: the typeface message text is set in.
/// Each is one of Apple's own system designs, so every language Conduit
/// ships and every Dynamic Type size is covered, as the default is. Only
/// transcript prose takes it: code stays monospaced and chrome stays SF.
enum ChatFontStyle: String, CaseIterable, Equatable {
    case standard
    case rounded
    case serif
    case mono

    var displayName: String {
        switch self {
        case .standard: AppLocalization.string("Default")
        case .rounded: AppLocalization.string("Rounded", table: .chat)
        case .serif: AppLocalization.string("Serif", table: .chat)
        case .mono: AppLocalization.string("Mono", table: .chat)
        }
    }

    /// The same design for SwiftUI text: list markers and the Settings
    /// preview.
    var fontDesign: Font.Design {
        switch self {
        case .standard: .default
        case .rounded: .rounded
        case .serif: .serif
        case .mono: .monospaced
        }
    }

    var design: UIFontDescriptor.SystemDesign {
        switch self {
        case .standard: .default
        case .rounded: .rounded
        case .serif: .serif
        case .mono: .monospaced
        }
    }
}

/// Everything transcript text renders with: the size step and the
/// typeface. Gate inputs and render caches compare and key on the whole
/// value, so neither a size nor a style change can be served stale output.
struct ChatTextAppearance: Hashable {
    var size: ChatTextSize
    var style: ChatFontStyle = .standard
    /// Text-size steps a wide window's chat column adds on top of the
    /// system's (`ReadableWidth.textSteps`). Zero on a phone and
    /// beside the list.
    var widthSteps: Int = 0
    /// How much those steps grow transcript text: body text's growth from
    /// the system's size to the size the steps reach (19 pt over 17 for
    /// one step at the default size). Transcript fonts multiply their
    /// point size by it rather than resolving at the larger size, which
    /// an iPad app on a Mac ignores.
    var widthScale: CGFloat = 1

    /// This appearance in a column that stepped its text up `steps` sizes
    /// from the system's size (`ChatTypography.widthScale`), or on a Mac
    /// grew it by `column.scale`; nil outside such a column.
    func widened(steps: Int, in column: ColumnText?) -> ChatTextAppearance {
        guard let column else { return self }
        var appearance = self
        appearance.widthScale = ChatTypography.widthScale(steps: steps, from: column.base) * column.scale
        appearance.widthSteps = appearance.widthScale == 1 ? 0 : steps
        return appearance
    }

    /// Each size in the default typeface.
    static let smallest = ChatTextAppearance(size: .smallest)
    static let smaller = ChatTextAppearance(size: .smaller)
    static let `default` = ChatTextAppearance(size: .default)
    static let larger = ChatTextAppearance(size: .larger)
    static let largest = ChatTextAppearance(size: .largest)

    var scale: CGFloat { size.scale }

    /// The size's identity, plus the style when it isn't the default and
    /// the wide window's steps when there are any, so default keys stay
    /// what they were.
    var cacheIdentity: String {
        var identity = style == .standard ? size.cacheIdentity : "\(size.cacheIdentity)-\(style.rawValue)"
        if widthScale != 1 { identity += "-w\(widthSteps)x\(Int((widthScale * 1000).rounded()))" }
        return identity
    }
}

/// Sole authority for transcript-content font resolution. Both UIKit
/// (UIFont-returning) and SwiftUI (point-size/CGFloat-returning) consumers
/// resolve through here so settled Markdown, streaming Markdown, tables,
/// code, large documents, and source cards agree at the selected size.
enum ChatTypography {
    /// The size's preference key. Namespaced like ComposerReturnKey.
    static let preferenceKey = "conduit.chatTextSize"

    /// Initial/fallback value: existing users keep today's appearance.
    static let defaultSize: ChatTextSize = .default

    // MARK: Preference resolution

    /// Safe resolution of a persisted raw value: a missing or out-of-range
    /// value falls back to `.default` instead of trapping or clamping.
    static func resolve(rawValue: Int?) -> ChatTextSize {
        guard let rawValue, let size = ChatTextSize(rawValue: rawValue) else { return .default }
        return size
    }

    /// Reads the stored preference through UserDefaults (what @AppStorage
    /// uses), so the app and tests agree on one resolution path.
    static func stored(in defaults: UserDefaults = .standard) -> ChatTextSize {
        resolve(rawValue: defaults.object(forKey: preferenceKey) as? Int)
    }

    /// The chat text style's preference key, beside the size's.
    static let fontStylePreferenceKey = "conduit.chatFontStyle"

    /// A missing or unknown stored style (a newer app's) reads as the
    /// default.
    static func resolveStyle(rawValue: String?) -> ChatFontStyle {
        rawValue.flatMap(ChatFontStyle.init(rawValue:)) ?? .standard
    }

    // MARK: Semantic roles

    /// Transcript-content roles. Each maps to the same base Dynamic Type
    /// style the renderer used before this abstraction existed, so
    /// `.default` preserves today's exact appearance.
    enum Role: Equatable {
        /// Paragraphs, list items, quotes (with caller-applied styling
        /// handled here), callout bodies, columns, streaming text.
        case body
        /// Markdown headings by level (1...n).
        case heading(level: Int)
        /// Quote text — italic, like today.
        case quote
        /// Table header cells — bold caption.
        case tableHeader
        /// Table body cells.
        case tableBody
        /// Readable reasoning/thinking text.
        case thinking
        /// Fenced code blocks — monospaced.
        case blockCode
        /// Source text shown around rich Markdown previews (Mermaid/LaTeX
        /// render cards, guarded oversized sources) — monospaced caption.
        case sourceCode

        /// Code, which is set monospaced in every chat text style.
        var isCode: Bool {
            switch self {
            case .blockCode, .sourceCode: true
            default: false
            }
        }
    }

    // MARK: Scale

    static func scale(for size: ChatTextSize) -> CGFloat { size.scale }

    /// Scales an already-resolved (Dynamic Type aware) font. The descriptor
    /// — family, weight, symbolic traits — is preserved; only the point
    /// size grows or shrinks.
    static func scaledFont(_ base: UIFont, chatSize: ChatTextSize) -> UIFont {
        guard chatSize != .default else { return base }
        return base.withSize(base.pointSize * chatSize.scale)
    }

    /// Scales a fixed layout dimension (e.g. list-marker column widths) so
    /// chrome-adjacent content geometry keeps up with the text it hosts.
    static func dimension(_ value: CGFloat, chatSize: ChatTextSize) -> CGFloat {
        value * chatSize.scale
    }

    static func dimension(_ value: CGFloat, appearance: ChatTextAppearance) -> CGFloat {
        dimension(value, chatSize: appearance.size) * appearance.widthScale
    }

    // MARK: Wide windows

    /// The standard (not accessibility) text sizes, smallest first: the
    /// ones a wide window's steps move through.
    static let standardCategories: [UIContentSizeCategory] = [
        .extraSmall, .small, .medium, .large, .extraLarge, .extraExtraLarge, .extraExtraExtraLarge
    ]

    /// The same sizes for SwiftUI, so the column and its transcript step
    /// through the same ones (a test holds them to one another).
    static let standardDynamicTypeSizes: [DynamicTypeSize] = [
        .xSmall, .small, .medium, .large, .xLarge, .xxLarge, .xxxLarge
    ]

    /// Body text's point size at each standard size, as iOS sets it. Fixed
    /// rather than asked of UIFont: an iPad app on a Mac appears to get the
    /// same font at every size, and the transcript would never grow.
    static let standardBodySizes: [CGFloat] = [14, 15, 16, 17, 19, 21, 23]

    /// How much `steps` sizes up from `base` grow body text, stopping at
    /// the largest standard size: from what the system draws at `base` to
    /// iOS's size at the stepped one, so the column shows iOS's stepped
    /// size whatever the system draws (a Mac's body text appears to be the
    /// same at every size). An accessibility size, already larger, doesn't
    /// grow.
    static func widthScale(steps: Int, from base: DynamicTypeSize, drawn: [CGFloat] = ChatTypography.drawnBodySizes) -> CGFloat {
        guard steps > 0, let index = standardDynamicTypeSizes.firstIndex(of: base), drawn[index] > 0 else { return 1 }
        let grown = min(standardBodySizes.count - 1, index + steps)
        return max(1, standardBodySizes[grown] / drawn[index])
    }

    /// The default size's place among the standard sizes (`.large`).
    static let defaultIndex = 3

    /// Body text's size at each standard size as this system draws it,
    /// looked up once: the sizes are named, so a Text Size change doesn't
    /// move them.
    static let drawnBodySizes: [CGFloat] = standardCategories.map {
        UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: $0)).pointSize
    }

    /// What text a column stepped up from `base` to `category` should grow
    /// by that the system didn't give it: iOS's body size at `category`
    /// over what the system drew there (`drawn`, body text at each
    /// standard size), so it lands where the transcript's `widthScale`
    /// does. One without a stepped column, where the system sizes text as
    /// iOS does, and at an accessibility size; never less than one.
    static func missingGrowth(
        at category: UIContentSizeCategory,
        from base: DynamicTypeSize?,
        drawn: [CGFloat] = ChatTypography.drawnBodySizes
    ) -> CGFloat {
        guard let base,
              let index = standardCategories.firstIndex(of: category),
              let baseIndex = standardDynamicTypeSizes.firstIndex(of: base),
              index > baseIndex, drawn[index] > 0 else { return 1 }
        return max(1, standardBodySizes[index] / drawn[index])
    }

    /// `category` moved `steps` sizes down: the system's size under a
    /// column that stepped its environment up.
    static func lowered(_ category: UIContentSizeCategory, by steps: Int) -> UIContentSizeCategory {
        guard steps > 0, let index = standardCategories.firstIndex(of: category) else { return category }
        return standardCategories[max(0, index - steps)]
    }

    // MARK: Font resolution

    /// Resolves a role's font at the selected chat size. The optional trait
    /// collection makes Dynamic Type behavior unit-testable; production
    /// call sites pass nil and resolve against the current system setting
    /// (identical to the pre-feature `UIFont.preferredFont` calls).
    static func font(
        for role: Role,
        chatSize: ChatTextSize,
        compatibleWith traits: UITraitCollection? = nil
    ) -> UIFont {
        scaledFont(baseFont(for: role, compatibleWith: traits), chatSize: chatSize)
    }

    /// Resolves a role's font at the selected size, in the selected
    /// typeface. What every transcript view draws with.
    static func font(
        for role: Role,
        appearance: ChatTextAppearance,
        compatibleWith traits: UITraitCollection? = nil
    ) -> UIFont {
        let resolved = styled(font(for: role, chatSize: appearance.size, compatibleWith: traits), role: role, style: appearance.style)
        guard appearance.widthScale != 1 else { return resolved }
        return resolved.withSize(resolved.pointSize * appearance.widthScale)
    }

    /// The words being typed or waiting to be sent: `style` as the view's
    /// surroundings size it (Dynamic Type and a wide column's growth) times
    /// Chat text size, so body text is the size it's sent at. The size alone:
    /// the chat text style is the transcript's.
    static func typedFont(
        _ style: UIFont.TextStyle,
        in sizeCategory: ContentSizeCategory,
        from column: ColumnText?,
        chatSize: ChatTextSize
    ) -> UIFont {
        scaledFont(.preferredFont(forTextStyle: style, in: sizeCategory, from: column), chatSize: chatSize)
    }

    /// `font(for:appearance:)` for a view that resolves against its
    /// environment's text size, which a wide window's column has already
    /// stepped up (`readableChatColumn`): it resolves at the system's size
    /// and grows by the column's scale, as the rest of the transcript does,
    /// rather than resolving at the stepped size, which a Mac ignores.
    static func font(
        for role: Role,
        appearance: ChatTextAppearance,
        environmentCategory: ContentSizeCategory
    ) -> UIFont {
        font(
            for: role,
            appearance: appearance,
            compatibleWith: UITraitCollection(
                preferredContentSizeCategory: lowered(UIContentSizeCategory(environmentCategory), by: appearance.widthSteps)
            )
        )
    }

    /// `font` in `style`'s design, its size and bold or italic kept. Code
    /// roles stay monospaced whatever the style.
    static func styled(_ font: UIFont, role: Role, style: ChatFontStyle) -> UIFont {
        guard style != .standard, !role.isCode,
              let descriptor = font.fontDescriptor.withDesign(style.design) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    /// The unscaled (Dynamic Type only) base font for a role. Kept separate
    /// so `Default` resolution is exactly the historical font.
    static func baseFont(
        for role: Role,
        compatibleWith traits: UITraitCollection? = nil
    ) -> UIFont {
        switch role {
        case .body:
            return preferred(.body, traits)
        case .heading(let level):
            return preferred(headingStyle(for: level), traits).withTraits(.traitBold)
        case .quote:
            return preferred(.body, traits).withTraits(.traitItalic)
        case .tableHeader:
            return preferred(.caption1, traits).withTraits(.traitBold)
        case .tableBody:
            return preferred(.footnote, traits)
        case .thinking:
            return preferred(.callout, traits)
        case .blockCode:
            return .monospacedSystemFont(ofSize: preferred(.footnote, traits).pointSize, weight: .regular)
        case .sourceCode:
            return .monospacedSystemFont(ofSize: preferred(.caption1, traits).pointSize, weight: .regular)
        }
    }

    /// Dynamic Type text style for a Markdown heading level — the same
    /// mapping MarkdownHeading has always used (h1 → title2 … h4+ →
    /// subheadline), bold applied above.
    static func headingStyle(for level: Int) -> UIFont.TextStyle {
        switch level {
        case 1: .title2
        case 2: .title3
        case 3: .headline
        default: .subheadline
        }
    }

    private static func preferred(_ style: UIFont.TextStyle, _ traits: UITraitCollection?) -> UIFont {
        if let traits {
            return UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
        }
        return UIFont.preferredFont(forTextStyle: style)
    }
}

// MARK: - Environment

/// Environment propagation of the selected chat text size. The default is
/// `.default` — subtrees that never receive the injection (Settings,
/// Kanban, previews, tests) keep rendering exactly as before, which is what
/// keeps this a chat-only preference rather than an app-wide one.
private struct ChatTextSizeEnvironmentKey: EnvironmentKey {
    static let defaultValue: ChatTextAppearance = .default
}

/// The text-size steps a wide window's chat column adds
/// (`readableChatColumn`), for the chat root to fold into its appearance.
private struct ChatWidthTextStepsEnvironmentKey: EnvironmentKey {
    static let defaultValue = 0
}

/// What a column that steps its text hands the text inside it.
private struct ColumnTextEnvironmentKey: EnvironmentKey {
    static let defaultValue: ColumnText? = nil
}

/// What a column that grows its text with its width (`readableChatColumn`,
/// `readableSettingsColumn`) hands the text inside it: the system's size
/// its steps start from, which the transcript's and cards' growth start
/// from, and on a Mac, which draws text styles at one size, the scale its
/// text grows by in points instead (1 elsewhere).
struct ColumnText: Equatable {
    var base: DynamicTypeSize
    var scale: CGFloat = 1
}

extension EnvironmentValues {
    var chatWidthTextSteps: Int {
        get { self[ChatWidthTextStepsEnvironmentKey.self] }
        set { self[ChatWidthTextStepsEnvironmentKey.self] = newValue }
    }

    /// Nil outside a column that steps its text.
    var columnText: ColumnText? {
        get { self[ColumnTextEnvironmentKey.self] }
        set { self[ColumnTextEnvironmentKey.self] = newValue }
    }

    /// The transcript typography this subtree renders content with, size
    /// and typeface (the name predates the typeface). Injected at the chat
    /// root; read by MarkdownText and friends.
    var chatTextSize: ChatTextAppearance {
        get { self[ChatTextSizeEnvironmentKey.self] }
        set { self[ChatTextSizeEnvironmentKey.self] = newValue }
    }
}

extension View {
    /// SwiftUI text the user typed, queued or is about to type over, at
    /// Chat text size (`ChatTypography.typedFont`). At the default size it
    /// keeps `font`, or with none the font it already had.
    func typedTextFont(_ style: UIFont.TextStyle = .body, default font: ScaledFont? = nil) -> some View {
        modifier(TypedTextFont(style: style, font: font))
    }

    /// Chat text size for a chat drawn outside `ChatView`, which sets its
    /// own: the pane beside it, a chat window, the Work panel and Studio's
    /// Room.
    func chatTextSizeFromSettings() -> some View {
        modifier(ChatTextSizeFromSettings())
    }
}

private struct TypedTextFont: ViewModifier {
    let style: UIFont.TextStyle
    let font: ScaledFont?
    @Environment(\.chatTextSize) private var chatTextSize
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.columnText) private var columnText
    @Environment(\.font) private var inherited

    func body(content: Content) -> some View {
        content.font(resolved)
    }

    private var resolved: Font? {
        guard chatTextSize.size == .default else {
            return Font(ChatTypography.typedFont(style, in: sizeCategory, from: columnText, chatSize: chatTextSize.size))
        }
        return font?.font(in: columnText) ?? inherited
    }
}

private struct ChatTextSizeFromSettings: ViewModifier {
    @AppStorage(ChatTypography.preferenceKey) private var chatTextSizeRaw = ChatTypography.defaultSize.rawValue

    func body(content: Content) -> some View {
        content.environment(\.chatTextSize, ChatTextAppearance(size: ChatTypography.resolve(rawValue: chatTextSizeRaw)))
    }
}

extension UIFont {
    /// The text style's font at `sizeCategory`, the view's environment
    /// size: a wide window's chat column steps it up (`readableChatColumn`),
    /// which the app-wide `preferredFont(forTextStyle:)` doesn't see. In a
    /// column stepped up from `column.base` (`columnText`), where the
    /// system draws the stepped size smaller than iOS does, it grows the
    /// rest of the way by point size, as the transcript does, and on a Mac
    /// by the column's scale.
    static func preferredFont(
        forTextStyle style: UIFont.TextStyle,
        in sizeCategory: ContentSizeCategory,
        from column: ColumnText? = nil
    ) -> UIFont {
        let category = UIContentSizeCategory(sizeCategory)
        let font = preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
        let growth = ChatTypography.missingGrowth(at: category, from: column?.base) * (column?.scale ?? 1)
        return growth == 1 ? font : font.withSize(font.pointSize * growth)
    }
}
