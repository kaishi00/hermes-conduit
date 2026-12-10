import Foundation

/// A notice Hermes shows in a chat (`notification.show`): credit and plan
/// window warnings, a plugin's in-chat message (`PluginContext.post_message`),
/// startup and memory-provider warnings, a slow agent start, the low-disk
/// prune advisor, the in-chat `/login` steps (issue 4222). Hermes Desktop
/// shows them as toasts and the TUI in its transcript; Conduit draws each as
/// a muted row in the chat it arrived in, kept on the device as the chat's
/// own notes are, since Hermes never stores them.
struct HermesNotice: Equatable {
    enum Level: String, CaseIterable {
        case info, warn, error, success
    }

    /// Hermes' key for a notice it updates in place or clears
    /// (`credits.usage`, `plugin-message:<plugin>:<id>`); nil for a one-off.
    let key: String?
    /// The notice's own id, when Hermes gives one.
    let id: String?
    let text: String
    let level: Level
    /// The longer explanation some notices carry (the prune advisor's
    /// storage breakdown), shown under the text when opened.
    let detail: String?

    /// What a notice row's `displayKind` starts with; its level follows.
    static let displayKindPrefix = "conduit.notice."

    init(key: String?, id: String?, text: String, level: Level, detail: String?) {
        self.key = key
        self.id = id
        self.text = text
        self.level = level
        self.detail = detail
    }

    /// `notification.show`'s payload; nil without text.
    init?(payload: [String: AnyCodable]?) {
        let text = payload?["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return nil }
        self.text = text
        self.key = Self.nonEmpty(payload?["key"]?.stringValue)
        self.id = Self.nonEmpty(payload?["id"]?.stringValue)
        self.level = Level(rawValue: payload?["level"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "") ?? .info
        self.detail = Self.nonEmpty(payload?["detail"]?.stringValue)
    }

    /// A keyed notice's row in a chat: one per key and chat, so the same
    /// key updates the row in place and a clear finds it. Local notes'
    /// `slash-` prefix keeps it through a rebuild from Hermes' rows and lets
    /// its long-press Remove it.
    static func rowID(forKey key: String, chat: String) -> String { "slash-notice-\(chat)-\(key)" }

    var displayKind: String { Self.displayKindPrefix + level.rawValue }

    /// A notice row's level, read from its `displayKind`; nil for any other row.
    static func level(displayKind: String?) -> Level? {
        guard let displayKind, displayKind.hasPrefix(displayKindPrefix) else { return nil }
        return Level(rawValue: String(displayKind.dropFirst(displayKindPrefix.count))) ?? .info
    }

    /// The text without the mark Hermes starts it with ("⚠ ", "• ", "✓ ",
    /// "✕ "), which the row's own symbol stands for.
    static func shownText(_ text: String) -> String {
        // By scalar: "⚠️" (with VS16) is another Character than a bare "⚠".
        let marks: Set<Unicode.Scalar> = ["\u{2022}", "\u{26A0}", "\u{2713}", "\u{2715}", "\u{2717}", "\u{2139}", "\u{2714}", "\u{274C}"]
        var scalars = Substring(text).unicodeScalars
        guard let first = scalars.first, marks.contains(first) else { return text }
        scalars = scalars.dropFirst()
        // A variation selector after the mark (⚠️) goes with it.
        while let scalar = scalars.first, scalar.properties.isVariationSelector { scalars = scalars.dropFirst() }
        let trimmed = String(scalars).trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? text : trimmed
    }

    private static func nonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
