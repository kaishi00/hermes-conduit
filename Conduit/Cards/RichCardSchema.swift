//
//  RichCardSchema.swift
//  Conduit
//
//  Rich cards (maps, places, stats, charts, forecasts, comparisons, steps,
//  media, contacts, statuses, and the board kinds: tables, timelines,
//  checklists, lists, progress and callouts) are defined once, in hermes-conduit-notifier's
//  cards/card-schema.json. This app ships a byte-identical copy
//  (card-schema.json beside this file); scripts/check-card-schema.py fails
//  CI when it was never the plugin's, and warns when it's only behind the
//  plugin's main. Only the rules name a card's fields: the live models'
//  show_on_screen parameter is built from the copy, and normalizing walks
//  it, the same way the plugin's card_schema.py does. Both run the
//  plugin's cards/card-vectors.json (RichCardSchemaTests):
//
//  - a table's cells and column names are made text first, so each keeps
//    its place (prepared);
//  - unknown keys are dropped;
//  - text has control characters turned into spaces and hidden bidi and
//    zero-width characters dropped (in a line each shows as U+FFFD, and a
//    line is never trimmed), is trimmed, and is cut to maxLength code points (a URL that's too long, or holds a space,
//    quote, bracket or parenthesis, is invalid instead);
//  - an invalid optional value is dropped, an invalid list item is dropped
//    (then the list is cut to maxItems), and an invalid required value
//    makes its object invalid;
//  - enums match without regard to case and come out as the schema writes
//    them;
//  - then the schema's rules: a card keeps only its type's fields and needs
//    its type's own; a route only on a map whose places all survived,
//    naming places in the list, from one to another; a place card keeps
//    its first place; a place's or person's photo needs an https url; a
//    chart keeps the series that fit its labels, as many as its kind draws
//    (one, never negative, for a pie); a forecast needs a source and something
//    to show, and drops a day whose low is above its high; a comparison
//    recommends one option at most; media needs a source and https links,
//    and an image has no duration or artwork; a contact keeps only a phone and an email
//    that look like one, and a person's message only with their phone or email; a
//    table keeps the rows with one cell per column; a checklist keeps one
//    item per text; a list item's photo needs an https url; a progress goal
//    is above 0; a diff hunk keeps the lines that start with +, - or a
//    space, a binary file no lines, and an id only the host's; a live name
//    is kept on the first card of a set that has it.
//  - a diff line (format line) keeps its spaces: never trimmed. The plugin
//    reads a patch into those lines; the app only ever sees them read.
//  - a card's code (format code) keeps its line breaks and tabs, drops the
//    hidden characters, is never trimmed, and is invalid past maxLength.
//  - card code (an interactive card's state, code, bind and on, run
//    buttons, slider, stepper and segmented fields, nested sections) follows
//    the plugin's rules for it, so both sides keep the same card.
//

import Foundation

struct RichCardSchema {
    let version: Int
    let maxCards: Int
    /// The card's JSON Schema, as the file has it.
    let card: [String: Any]

    /// The bundled copy; nil only in a build that lost the file, where
    /// cards are simply never drawn or offered.
    static let bundled: RichCardSchema? = {
        guard let url = Bundle.main.url(forResource: "card-schema", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return RichCardSchema(data: data)
    }()

    init?(data: Data) {
        guard let definition = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = definition["version"] as? Int,
              let maxCards = definition["max_cards"] as? Int,
              let card = definition["card"] as? [String: Any] else { return nil }
        self.version = version
        self.maxCards = maxCards
        self.card = card
    }

    // MARK: Normalizing

    /// The valid cards in `value`, normalized; invalid ones are dropped.
    /// The cards a model sent, as the flat list the schema asks for: one
    /// card on its own, a `{"cards": ...}` wrapper, or the list inside
    /// another list (`[[{...}]]`), each of these inside the others too, a
    /// JSON string of them sitting in the list or the wrapper included, as
    /// the plugin's conduit_show reads them (notifier #876, #878, 879: a
    /// smaller model retried a board for 35 minutes over its wrapping). Past
    /// eight levels the cards are left as they are, and refused.
    /// A JSON string that doesn't parse is left as it is, and `broken` hears
    /// where it stopped (`notJSONProblem`), as conduit_show's
    /// cards_not_json says (notifier #1006).
    static func unwrappedCards(_ value: Any?, depth: Int = 0, place: String = "cards",
                               broken: ((String) -> Void)? = nil) -> Any? {
        guard depth <= 8 else { return value }
        var value = value
        if let text = cardJSON(value) {
            do {
                value = try JSONSerialization.jsonObject(with: Data(text.utf8))
            } catch {
                broken?(notJSONProblem(text, error: error, place: place))
                return value
            }
        }
        if let card = value as? [String: Any] {
            if let inner = cardsInWrapper(card) { return unwrappedCards(inner, depth: depth + 1, place: place, broken: broken) }
            return [card]
        }
        guard let list = value as? [Any] else { return value }
        // One string alone in the list is still "cards" to the model.
        let alone = depth == 0 && list.count == 1
        return list.enumerated().flatMap { index, item -> [Any] in
            let opens = item is [Any] || cardJSON(item) != nil || (item as? [String: Any]).flatMap(cardsInWrapper) != nil
            guard opens else { return [item] }
            let opened = unwrappedCards(item, depth: depth + 1, place: alone ? place : "\(place)[\(index)]", broken: broken)
            return (opened as? [Any]) ?? [opened as Any]
        }
    }

    /// The words every cards_not_json problem carries.
    static let notJSONMark = "sent as a JSON string that doesn't parse"

    /// Where a cards string stops parsing, with the text around that spot,
    /// for the model to fix it instead of guessing: one blamed French quotes
    /// and stripped every apostrophe and accent when a } was missing
    /// (notifier #1006, 2026-11-22).
    static func notJSONProblem(_ text: String, error: Error, place: String = "cards") -> String {
        let info = (error as NSError).userInfo
        var detail = (info[NSDebugDescriptionErrorKey] as? String) ?? "invalid JSON"
        var near = ""
        if let index = info["NSJSONSerializationErrorIndex"] as? Int {
            detail += " at character \(index)"
            let bytes = Array(text.utf8)
            let spot = min(max(index, 0), bytes.count)
            let slice = bytes[max(0, spot - 40)..<min(bytes.count, spot + 40)]
            near = String(decoding: slice, as: UTF8.self).replacingOccurrences(of: "\n", with: " ")
        }
        let nearText = near.isEmpty ? "" : ", near: \"\(near)\""
        return "\(place): \(notJSONMark) (\(detail)\(nearText)), its cards left out. Send cards as an array of card objects, not a string. Quotes, apostrophes and accents are fine as they are; check that every { and [ is closed."
    }

    /// Whether `value` reads as cards sent as JSON text: a list or an object.
    static func looksLikeCardJSON(_ value: Any?) -> Bool { cardJSON(value) != nil }

    /// What a `{"cards": ...}` around cards holds: a list, one card, or a
    /// JSON string of them. Nil for a card of its own.
    private static func cardsInWrapper(_ value: [String: Any]) -> Any? {
        guard value["type"] == nil, let inner = value["cards"],
              inner is [Any] || inner is [String: Any] || cardJSON(inner) != nil else { return nil }
        return inner
    }

    /// A string that may be cards sent as JSON: a list or an object.
    private static func cardJSON(_ value: Any?) -> String? {
        guard let text = value as? String,
              let first = text.trimmingCharacters(in: .whitespacesAndNewlines).first,
              first == "[" || first == "{" else { return nil }
        return text
    }

    func normalizeCards(_ value: Any?, allowFrames: Bool = true) -> [[String: Any]] {
        guard let list = value as? [Any] else { return [] }
        var cards: [[String: Any]] = []
        var live: Set<String> = []
        for raw in list {
            if cards.count == maxCards { break }
            guard var card = normalizeCard(raw) else { continue }
            if let name = card["live"] as? String, !live.insert(name).inserted {
                card["live"] = nil
                card["frames"] = nil
            }
            if !allowFrames {
                card["frames"] = nil
            }
            cards.append(card)
        }
        return cards
    }

    /// One card, or nil when it isn't valid.
    func normalizeCard(_ raw: Any) -> [String: Any]? {
        let raw = Self.prepared(raw)
        guard case .valid(let value) = Self.normalize(card, raw), let normalized = value as? [String: Any] else {
            return nil
        }
        return Self.applyRules(normalized, raw: raw as? [String: Any] ?? [:])
    }

    /// What a table cell with nothing in it reads as.
    static let blankCell = "\u{2013}"

    /// A table's cells and column names as text, so a number, a blank or a
    /// null keeps its place in the row (the plugin's _prepared): a string
    /// stays as it is (an empty one is a dash), a number becomes its digits,
    /// anything else is a dash. A media card's shorthand string or item
    /// `media` path is expanded into an image item.
    static func prepared(_ raw: Any) -> Any {
        guard var object = raw as? [String: Any],
              let kind = (object["type"] as? String).map({ cleanText($0).lowercased() }) else { return raw }
        if kind == "media" {
            return preparedMedia(object)
        }
        if kind == "composed", let sections = object["sections"] as? [Any] {
            // A table among its elements, as a table card's.
            object["sections"] = sections.map { section -> Any in
                guard var section = section as? [String: Any], let items = section["items"] as? [Any] else { return section }
                section["items"] = items.map { item -> Any in (item as? [String: Any]).map(withCells) ?? item }
                return section
            }
            return object
        }
        return kind == "table" ? withCells(object) : raw
    }

    /// A table's cells as texts, numbers as they'd be written.
    private static func withCells(_ raw: [String: Any]) -> [String: Any] {
        guard var table = raw["table"] as? [String: Any] else { return raw }
        var object = raw
        if let columns = table["columns"] as? [Any] {
            table["columns"] = columns.map(cell)
        }
        if let rows = table["rows"] as? [Any] {
            table["rows"] = rows.map { row -> Any in (row as? [Any]).map { $0.map(cell) } ?? row }
        }
        object["table"] = table
        return object
    }

    /// Expands shorthand local-image forms on a media card (the plugin's
    /// `_prepared_media`).
    private static func preparedMedia(_ raw: [String: Any]) -> [String: Any] {
        if let mediaString = raw["media"] as? String {
            var copy = raw
            copy["media"] = [["kind": "image", "url": mediaString]]
            return copy
        }
        guard let list = raw["media"] as? [Any] else { return raw }
        var expanded: [Any] = []
        var changed = false
        for item in list {
            if let mediaString = item as? String {
                expanded.append(["kind": "image", "url": mediaString])
                changed = true
            } else if var dict = item as? [String: Any], dict["url"] == nil, let mediaString = dict["media"] as? String {
                dict["url"] = mediaString
                if dict["kind"] == nil { dict["kind"] = "image" }
                expanded.append(dict)
                changed = true
            } else {
                expanded.append(item)
            }
        }
        guard changed else { return raw }
        var copy = raw
        copy["media"] = expanded
        return copy
    }

    static func cell(_ value: Any) -> Any {
        if let text = value as? String {
            return cleanText(text).isEmpty ? blankCell : text
        }
        guard let number = value as? NSNumber, !isBoolean(number) else { return blankCell }
        let double = number.doubleValue
        guard double.isFinite, abs(double) < 1e15 else { return blankCell }
        if double.rounded() == double {
            return String(Int(double))
        }
        return "\(double)"
    }

    private enum Outcome {
        case valid(Any)
        case invalid
    }

    private static func normalize(_ schema: [String: Any], _ value: Any) -> Outcome {
        switch schema["type"] as? String {
        case "object":
            guard let object = value as? [String: Any] else { return .invalid }
            let required = Set(schema["required"] as? [String] ?? [])
            var result: [String: Any] = [:]
            for (key, inner) in schema["properties"] as? [String: Any] ?? [:] {
                guard let inner = inner as? [String: Any] else { continue }
                guard let given = object[key], !(given is NSNull) else {
                    if required.contains(key) { return .invalid }
                    continue
                }
                switch normalize(inner, given) {
                case .valid(let clean): result[key] = clean
                case .invalid: if required.contains(key) { return .invalid }
                }
            }
            return .valid(result)
        case "array":
            guard let list = value as? [Any], let itemSchema = schema["items"] as? [String: Any] else { return .invalid }
            let maxItems = schema["maxItems"] as? Int
            var items: [Any] = []
            for raw in list {
                if let maxItems, items.count == maxItems { break }
                if case .valid(let clean) = normalize(itemSchema, raw) { items.append(clean) }
            }
            if items.count < (schema["minItems"] as? Int ?? 0) { return .invalid }
            return .valid(items)
        case "string":
            guard let raw = value as? String else { return .invalid }
            let limit = schema["maxLength"] as? Int
            if schema["format"] as? String == "code" {
                // A card's code keeps its line breaks and tabs: never trimmed.
                let code = cleanCode(raw)
                guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .invalid }
                if let limit, code.unicodeScalars.count > limit { return .invalid }
                return .valid(code)
            }
            if schema["format"] as? String == "line" {
                // A line of code or text keeps its spaces: never trimmed.
                let line = cleanLine(raw)
                guard !line.isEmpty else { return .invalid }
                guard let limit, line.unicodeScalars.count > limit else { return .valid(line) }
                return .valid(String(String.UnicodeScalarView(line.unicodeScalars.prefix(limit))))
            }
            let text = cleanText(raw)
            guard !text.isEmpty else { return .invalid }
            if schema["format"] as? String == "uri" {
                guard isURI(text), limit.map({ text.unicodeScalars.count <= $0 }) ?? true else { return .invalid }
                return .valid(text)
            }
            if schema["format"] as? String == "media-uri" {
                if isURI(text), limit.map({ text.unicodeScalars.count <= $0 }) ?? true {
                    return .valid(text)
                }
                if let local = normalizeLocalMedia(text, limit: limit) {
                    return .valid(local)
                }
                return .invalid
            }
            var cut = text
            if let limit, text.unicodeScalars.count > limit {
                cut = String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit)))
                cut = trimmingTrailingWhitespace(cut)
            }
            if let options = schema["enum"] as? [String] {
                guard let option = options.first(where: { $0.lowercased() == cut.lowercased() }) else { return .invalid }
                return .valid(option)
            }
            return .valid(cut)
        case "number", "integer":
            guard let number = value as? NSNumber, !isBoolean(number) else { return .invalid }
            let double = number.doubleValue
            guard double.isFinite else { return .invalid }
            var clean: Any = double
            if schema["type"] as? String == "integer" {
                guard double.rounded() == double, abs(double) < 1e15 else { return .invalid }
                clean = Int(double)
            }
            if let minimum = (schema["minimum"] as? NSNumber)?.doubleValue, double < minimum { return .invalid }
            if let maximum = (schema["maximum"] as? NSNumber)?.doubleValue, double > maximum { return .invalid }
            return .valid(clean)
        case "boolean":
            guard let number = value as? NSNumber, isBoolean(number) else { return .invalid }
            return .valid(number.boolValue)
        default:
            return .invalid
        }
    }

    /// Invisible characters that can make text read differently from what it
    /// holds (Trojan Source, issue 1852): the bidi embeddings, overrides and
    /// isolates, and the zero-width space, word joiner and BOM (the plugin's
    /// _HIDDEN). ZWJ and ZWNJ stay (emoji, Persian and Indic spelling need
    /// them), and so do the plain marks LRM, RLM and ALM.
    static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x202A...0x202E, 0x2066...0x2069, 0x200B, 0x2060, 0xFEFF: return true
        default: return false
        }
    }

    /// Control characters become spaces and hidden ones are dropped; trimmed.
    static func cleanText(_ text: String) -> String {
        cleaned(text, hidden: nil).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What a text field shows: its line breaks and the spaces at its ends
    /// stay, as its user types them (the card runtime's cleanTyped).
    static func cleanTyped(_ text: String) -> String {
        cleaned(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"),
                hidden: nil, keeping: ["\n"])
    }

    /// Control characters become spaces; a hidden one becomes U+FFFD, so a
    /// line of code shows where one was and a copied patch doesn't hide it.
    static func cleanLine(_ text: String) -> String {
        cleaned(text, hidden: "\u{FFFD}")
    }

    /// A card's code: line breaks and tabs stay, other control characters
    /// become spaces and hidden ones are dropped (the plugin's _clean_code).
    static func cleanCode(_ text: String) -> String {
        cleaned(text.replacingOccurrences(of: "\r\n", with: "\n"), hidden: nil, keeping: ["\n", "\t"])
    }

    /// A board's Markdown fallback (issue 1867): a hidden character becomes
    /// U+FFFD, as in a line, and control characters other than line breaks
    /// and tabs become spaces, so the Markdown keeps its lines.
    static func cleanMarkdown(_ text: String) -> String {
        cleaned(text, hidden: "\u{FFFD}", keeping: ["\n", "\r", "\t"])
    }

    private static func cleaned(_ text: String, hidden: Unicode.Scalar?, keeping: Set<Unicode.Scalar> = []) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if keeping.contains(scalar) {
                scalars.append(scalar)
            } else if scalar.properties.generalCategory == .control {
                scalars.append(" ")
            } else if isHidden(scalar) {
                if let hidden { scalars.append(hidden) }
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    private static func trimmingTrailingWhitespace(_ text: String) -> String {
        var scalars = Array(text.unicodeScalars)
        while let last = scalars.last, CharacterSet.whitespacesAndNewlines.contains(last) { scalars.removeLast() }
        return String(String.UnicodeScalarView(scalars))
    }

    /// No spaces, quotes, brackets or parentheses: the plugin also puts a
    /// URL inside a Markdown link, where any of them could end it early.
    private static let uriExcluded = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()<>[]{}\"'`\\"))

    private static func isURI(_ text: String) -> Bool {
        let lowered = text.lowercased()
        guard lowered.hasPrefix("https://") || lowered.hasPrefix("http://") else { return false }
        let rest = text.unicodeScalars.dropFirst(lowered.hasPrefix("https://") ? 8 : 7)
        return !rest.isEmpty && !rest.contains { uriExcluded.contains($0) }
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    /// Each type's own fields, its main one first; a card keeps them and
    /// the shared ones, and nothing else.
    private static let typeFields: [String: [String]] = [
        "map": ["places", "route"], "place": ["places"], "places": ["places"], "stats": ["stats"],
        "chart": ["chart"], "weather": ["weather"], "comparison": ["options"], "steps": ["steps", "needs"],
        "media": ["media", "frames"], "contact": ["people"], "status": ["status"], "table": ["table"],
        "timeline": ["timeline"], "checklist": ["checklist"], "list": ["list", "ranked"],
        "progress": ["progress"], "callout": ["callout"], "diff": ["diff"], "review": ["review"],
        "composed": ["sections", "frames", "state", "code"],
    ]

    /// The cards about places; every other type can name a source.
    static let placeTypes: Set<String> = ["map", "place", "places"]

    /// A phone number's characters, and an address with nothing that could
    /// end a link or a header early, or add a header or recipient to its
    /// mailto: link (the plugin's _PHONE and _EMAIL).
    private static let phonePattern = try! NSRegularExpression(pattern: #"^[0-9+\-(). ]+$"#)
    private static let emailPattern = try! NSRegularExpression(
        pattern: #"^[^@\s<>()\[\]"'`,;:\\?#%&=]+@[^@\s<>()\[\]"'`,;:\\?#%&=]+\.[^@\s<>()\[\]"'`,;:\\?#%&=.]+$"#)

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func isPhone(_ text: String) -> Bool {
        let digits = text.unicodeScalars.filter { (48...57).contains($0.value) }.count
        return matches(phonePattern, text) && (3...20).contains(digits)
    }

    /// Allowed extensions for gateway-local card images (matching the plugin's
    /// `MEDIA_IMAGE_EXTENSIONS` and safe for UIImage decode; SVG excluded).
    static let mediaImageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "ico"]
    private static let localMediaBanned = CharacterSet(charactersIn: "\"'`\\<>{}")

    private static func isWindowsDrivePath(_ path: String) -> Bool {
        let scalars = Array(path.unicodeScalars.prefix(3))
        guard scalars.count == 3 else { return false }
        let drive = scalars[0].value
        let isLetter = (65...90).contains(drive) || (97...122).contains(drive)
        return isLetter && scalars[1] == ":" && (scalars[2] == "/" || scalars[2] == "\\")
    }

    /// A gateway-local image reference (`MEDIA:/path/shot.png`, POSIX
    /// absolute/`~/` path, Windows `~\` home-relative path, or Windows
    /// drive-letter path with an allowed image extension) normalized to
    /// `MEDIA:<posix-path>`, or nil when it isn't one (the plugin's
    /// `normalize_local_media`).
    static func normalizeLocalMedia(_ text: String, limit: Int? = nil) -> String? {
        var rawPath: String
        if text.prefix(6).lowercased() == "media:" {
            rawPath = String(text.dropFirst(6).drop { $0 == " " || $0 == "\t" })
        } else {
            rawPath = text
        }
        if isWindowsDrivePath(rawPath) || rawPath.hasPrefix("~\\") {
            rawPath = rawPath.replacingOccurrences(of: "\\", with: "/")
        } else if !(rawPath.hasPrefix("/") || rawPath.hasPrefix("~/")) {
            return nil
        }
        guard !rawPath.unicodeScalars.contains(where: { localMediaBanned.contains($0) }) else { return nil }
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains("..") else { return nil }
        guard let basename = segments.last, let dot = basename.lastIndex(of: "."), dot > basename.startIndex else { return nil }
        let ext = basename[basename.index(after: dot)...].lowercased()
        guard mediaImageExtensions.contains(ext) else { return nil }
        let normalized = "MEDIA:\(rawPath)"
        if let limit, normalized.unicodeScalars.count > limit { return nil }
        return normalized
    }

    static func isLocalMedia(_ value: Any?) -> Bool {
        guard let text = value as? String, text.hasPrefix("MEDIA:") else { return false }
        return normalizeLocalMedia(text) == text
    }

    static func localMediaPath(_ value: String) -> String? {
        guard isLocalMedia(value) else { return nil }
        return String(value.dropFirst(6))
    }

    private static func isHTTPS(_ value: Any?) -> Bool {
        (value as? String).map { $0.prefix(8).lowercased() == "https://" } ?? false
    }

    static func isEmail(_ text: String) -> Bool {
        matches(emailPattern, text)
    }

    /// The card after the schema's rules, or nil when they drop it.
    private static func applyRules(_ card: [String: Any], raw: [String: Any]) -> [String: Any]? {
        guard let type = card["type"] as? String, let fields = typeFields[type], let field = fields.first else { return nil }
        var keep = Set(fields).union(["type", "title", "live", "actions"])
        if !placeTypes.contains(type) { keep.insert("source") }
        var card = card.filter { keep.contains($0.key) }
        guard card[field] != nil else { return nil }
        // Buttons and fields are checked over the whole card (ids, the one
        // primary), sections first, then the foot's actions.
        var controls = Controls()
        // State first, so a field's value bind can name only a value the card has.
        if let state = card["state"] as? [[String: Any]] {
            let kept = stateRules(state)
            card["state"] = kept.isEmpty ? nil : kept
        }
        controls.states = Set((card["state"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        controls.hasCode = card["code"] != nil
        if type == "composed" {
            let sections = composedRules(card["sections"] as? [[String: Any]] ?? [], controls: &controls)
            guard !sections.isEmpty else { return nil }
            card["sections"] = sections
        }
        if let given = card["actions"] as? [[String: Any]] {
            let actions = given.compactMap { buttonRules($0, controls: &controls) }
            card["actions"] = actions.isEmpty ? nil : actions
        }
        if controls.code, card["code"] == nil {
            // With no code, no function runs: an on and a run button go, and
            // a bind stays only when there is state for it to read.
            card = withoutHandlers(card)
            if card["state"] == nil { card = withoutBinds(card) }
            if type == "composed", (card["sections"] as? [[String: Any]] ?? []).isEmpty { return nil }
        }
        if let givenFrames = card["frames"] as? [[String: Any]] {
            if card["live"] == nil {
                card["frames"] = nil
            } else {
                let localFrames = givenFrames.filter { isLocalMedia($0["url"]) }
                card["frames"] = localFrames.isEmpty ? nil : localFrames
            }
        }
        switch type {
        case "map", "place", "places":
            placeRules(&card, raw: raw)
        case "chart":
            guard let chart = chartRules(card["chart"] as? [String: Any] ?? [:]) else { return nil }
            card["chart"] = chart
        case "weather":
            var weather = card["weather"] as? [String: Any] ?? [:]
            if let days = weather["days"] as? [[String: Any]] {
                weather["days"] = days.filter { (($0["low"] as? NSNumber)?.doubleValue ?? 0) <= (($0["high"] as? NSNumber)?.doubleValue ?? 0) }
            }
            // An empty list counts as none.
            for key in ["hours", "days"] where (weather[key] as? [Any])?.isEmpty == true {
                weather.removeValue(forKey: key)
            }
            card["weather"] = weather
            guard card["source"] != nil, ["now", "hours", "days"].contains(where: { weather[$0] != nil }) else { return nil }
        case "comparison":
            var seen = false
            card["options"] = (card["options"] as? [[String: Any]] ?? []).map { option in
                guard (option["recommended"] as? Bool) == true else { return option }
                defer { seen = true }
                var option = option
                if seen { option["recommended"] = nil }
                return option
            }
        case "media":
            guard card["source"] != nil else { return nil }
            // The phone loads media over https, or gateway-local images through the gateway.
            let media = (card["media"] as? [[String: Any]] ?? []).filter { item in
                isHTTPS(item["url"]) || ((item["kind"] as? String) == "image" && isLocalMedia(item["url"]))
            }
            guard !media.isEmpty else { return nil }
            card["media"] = media.map { item in
                var item = item
                if item["kind"] as? String == "image" || (item["artwork"] != nil && !isHTTPS(item["artwork"])) {
                    item["artwork"] = nil
                }
                if item["kind"] as? String == "image" { item["duration"] = nil }
                if !isLocalMedia(item["url"]) { item["mtime"] = nil }
                return item
            }
        case "contact":
            card["people"] = (card["people"] as? [[String: Any]] ?? []).map { person in
                var person = person
                if let phone = person["phone"] as? String, !isPhone(phone) { person["phone"] = nil }
                if let email = person["email"] as? String, !isEmail(email) { person["email"] = nil }
                // A text goes to their number, or to their email over
                // iMessage, so there's none without either.
                if person["phone"] == nil && person["email"] == nil { person["message"] = nil }
                // The phone loads photos over https only.
                if let photo = person["photo"] as? [String: Any], !isHTTPS(photo["url"]) { person["photo"] = nil }
                return person
            }
        case "table":
            guard let table = tableRules(card["table"] as? [String: Any] ?? [:]) else { return nil }
            card["table"] = table
        case "checklist":
            var seen: Set<String> = []
            card["checklist"] = (card["checklist"] as? [[String: Any]] ?? []).filter { item in
                seen.insert((item["text"] as? String ?? "").lowercased()).inserted
            }
        case "list":
            card["list"] = (card["list"] as? [[String: Any]] ?? []).map { item in
                var item = item
                // The phone loads photos over https only.
                if let photo = item["photo"] as? [String: Any], !isHTTPS(photo["url"]) { item["photo"] = nil }
                return item
            }
        case "progress":
            let items = (card["progress"] as? [[String: Any]] ?? []).filter {
                (($0["goal"] as? NSNumber)?.doubleValue ?? 0) > 0
            }
            guard !items.isEmpty else { return nil }
            card["progress"] = items
        case "diff":
            card["diff"] = diffRules(card["diff"] as? [String: Any] ?? [:])
        case "review":
            guard let review = reviewRules(card["review"] as? [String: Any] ?? [:]) else { return nil }
            card["review"] = review
        default:
            break
        }
        return card
    }

    // MARK: Composed cards and buttons

    /// Each element kind's own fields, and those it needs (the plugin's
    /// _ELEMENT_FIELDS and _ELEMENT_NEEDS).
    private static let elementFields: [String: Set<String>] = [
        "text": ["text", "role", "tone", "bind"], "metric": ["value", "label", "change", "tone", "bind"],
        "badge": ["text", "tone", "bind"], "icon": ["symbol", "tone", "bind"], "image": ["url", "label", "mtime", "bind"],
        "progress": ["progress", "label", "tone", "bind"], "divider": [],
        "field": ["id", "input", "label", "value", "lines", "options", "min", "max", "step", "placeholder", "on", "bind"],
        "button": ["label", "action", "id", "target", "symbol", "style", "confirm", "on", "bind"],
        "chart": ["chart", "label", "bind"], "table": ["table", "label", "bind"],
    ]
    /// What each element kind's bind may set (the plugin's _BIND_TARGETS).
    /// An image's url and an open button's target never follow state.
    private static let bindTargets: [String: Set<String>] = [
        "text": ["text", "tone"], "metric": ["value", "label", "change", "tone"], "badge": ["text", "tone"],
        "icon": ["tone"], "image": ["label"], "progress": ["progress", "label", "tone"],
        "field": ["value"], "button": ["label", "target"],
        "chart": ["labels", "values", "label"], "table": ["rows", "label"],
    ]
    static let maxSectionDepth = 3
    private static let jsNamePattern = try! NSRegularExpression(pattern: #"^[A-Za-z_$][A-Za-z0-9_$]*$"#)
    /// JavaScript's reserved words and the names the card runtime gives the
    /// code (the plugin's _JS_RESERVED).
    private static let jsReserved: Set<String> = [
        "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else",
        "enum", "export", "extends", "false", "finally", "for", "function", "if", "import", "in", "instanceof",
        "new", "null", "return", "super", "switch", "this", "throw", "true", "try", "typeof", "var", "void",
        "while", "with", "yield", "let", "static", "implements", "interface", "package", "private", "protected",
        "public", "await", "async", "arguments", "eval", "undefined", "NaN", "Infinity", "globalThis", "self",
        "state", "derive", "value", "__proto__",
    ]
    private static let stateValueKeys = ["number", "text", "on", "numbers", "texts"]
    private static let elementNeeds: [String: [String]] = [
        "text": ["text"], "metric": ["value"], "badge": ["text"], "icon": ["symbol"], "image": ["url"],
        "progress": ["progress"], "divider": [], "field": ["id", "input"], "button": ["label", "action"],
        "chart": ["chart"], "table": ["table"],
    ]
    /// Which field fits which input.
    private static let fieldExtras: [String: Set<String>] = [
        "lines": ["text"], "placeholder": ["text"], "options": ["choice", "segmented"],
        "min": ["number", "slider", "stepper"], "max": ["number", "slider", "stepper"], "step": ["slider", "stepper"],
    ]
    static let maxFields = 6
    private static let secretParts = ["password", "passcode", "secret", "token", "apikey", "onetime", "privatekey",
                                      "recoverykey", "licensekey", "seedphrase", "verificationcode", "securitycode",
                                      "authcode", "backupcode", "passphrase", "totp", "masterkey", "credential",
                                      "2fa", "twofactor", "logincode", "accesscode", "unlockcode", "securitykey",
                                      "resetcode", "recoverycode", "activationcode", "authkey", "verificationkey",
                                      "backupkey",
                                      // The same in the languages Conduit ships, as a model writes
                                      // labels in the user's.
                                      "passwort", "kennwort", "contraseña", "motdepasse", "senha", "пароль",
                                      "hasło", "şifre", "katasandi", "パスワード", "暗証番号", "認証コード",
                                      "密码", "密碼", "验证码", "驗證碼", "비밀번호", "인증번호", "인증코드",
                                      "bestätigungscode", "verifizierungscode", "zugangscode",
                                      "códigodeverificación", "codigodeverificacion", "códigodeverificação",
                                      "codedevérification", "codedeverification", "codicediverifica",
                                      "kodeverifikasi", "doğrulamakodu", "kodweryfikacyjny", "кодподтверждения",
                                      "clavedeacceso", "contrasena"]
    private static let secretWords: Set<String> = ["pin", "otp", "cvv", "cvc", "mfa", "pincode", "mfacode"]
    private static let datePattern = try! NSRegularExpression(pattern: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2})?$"#)
    private static let numberPattern = try! NSRegularExpression(pattern: #"^-?[0-9]+(\.[0-9]+)?$"#)
    /// What an open button may open: web pages and the links iOS hands to
    /// Maps, Phone, Messages, Mail, Calendar and Reminders.
    static let openSchemes = ["https://", "maps:", "tel:", "sms:", "mailto:", "calshow:", "x-apple-reminderkit:"]
    private static let openBanned = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`\\<>"))

    /// What a card's buttons and fields have used so far.
    private struct Controls {
        var fields: Set<String> = []
        var taps: Set<String> = []
        var primary = false
        /// Whether a bind, an on or a run button is there, for the code check.
        var code = false
        /// Whether the card has code a run button can call, and the names of
        /// its state values a field's value can bind to.
        var hasCode = false
        var states: Set<String> = []
    }

    /// Whether a field's id, label or placeholder asks for a secret (the
    /// plugin's names_secret): read after NFKC, so full-width ＰＩＮ reads as
    /// pin, in lower case with everything but letters of any script and
    /// digits as spaces.
    static func namesSecret(_ text: String) -> Bool {
        var spaced = String.UnicodeScalarView()
        for scalar in text.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars {
            spaced.append(CharacterSet.alphanumerics.contains(scalar) ? scalar : " ")
        }
        let words = String(spaced).split(separator: " ").map(String.init)
        let joined = words.joined()
        return secretParts.contains { joined.contains($0) } || words.flatMap(scriptPieces).contains { secretWords.contains($0) }
    }

    /// A word split where ASCII letters and digits meet another script's
    /// letters, so "pin码" reads as pin and 码 (the plugin's _SCRIPT_SEAM).
    private static func scriptPieces(_ word: String) -> [String] {
        var pieces: [String] = []
        var piece = String.UnicodeScalarView()
        var pieceIsASCII: Bool?
        for scalar in word.unicodeScalars {
            if let pieceIsASCII, pieceIsASCII != scalar.isASCII {
                pieces.append(String(piece))
                piece = String.UnicodeScalarView()
            }
            piece.append(scalar)
            pieceIsASCII = scalar.isASCII
        }
        if !piece.isEmpty { pieces.append(String(piece)) }
        return pieces
    }

    /// Whether a date value with the shape names a real day and time (the
    /// plugin's _real_date), so the picker shows what a tap sends.
    static func isRealDate(_ value: String) -> Bool {
        guard matches(datePattern, value) else { return false }
        let digits = Array(value)
        func number(_ range: Range<Int>) -> Int { Int(String(digits[range])) ?? -1 }
        let year = number(0..<4), month = number(5..<7), day = number(8..<10)
        guard year >= 1, (1...12).contains(month) else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        guard (1...days).contains(day) else { return false }
        return digits.count == 10 || (number(11..<13) <= 23 && number(14..<16) <= 59)
    }

    /// A message a tap may send as the user's: never a command, a file
    /// reference or a shell line (the plugin's plain_message).
    static func isPlainMessage(_ text: String) -> Bool {
        !(text.hasPrefix("/") || text.hasPrefix("!") || text.contains("`") || matches(followUpMention, text))
    }

    /// Whether an open button's target is a link it may open.
    static func isOpenable(_ target: String) -> Bool {
        let lowered = target.lowercased()
        return openSchemes.contains { lowered.hasPrefix($0) } && !target.unicodeScalars.contains { openBanned.contains($0) }
    }

    private static func composedRules(_ sections: [[String: Any]], controls: inout Controls) -> [[String: Any]] {
        var depths: [String: Int] = [:]
        var layouts: [String: String] = [:]
        var placed: [[String: Any]] = []
        for given in sections {
            var section = given
            if section["columns"] != nil, section["layout"] as? String != "grid" { section["columns"] = nil }
            var depth = 1
            if let parent = section["in"] as? String {
                if let parentDepth = depths[parent], parentDepth < maxSectionDepth {
                    depth = parentDepth + 1
                } else {
                    section["in"] = nil
                }
            }
            if section["label"] != nil, layouts[section["in"] as? String ?? ""] != "tabs" { section["label"] = nil }
            if let id = section["id"] as? String {
                if depths[id] != nil {
                    section["id"] = nil
                } else {
                    depths[id] = depth
                    layouts[id] = section["layout"] as? String ?? "column"
                }
            }
            section["items"] = (section["items"] as? [[String: Any]] ?? []).compactMap { elementRules($0, controls: &controls) }
            placed.append(section)
        }
        return pruned(placed)
    }

    /// The sections without those with nothing of their own and nothing
    /// inside them, from the last up, so emptied children empty their
    /// parents too (the plugin's _pruned).
    private static func pruned(_ sections: [[String: Any]]) -> [[String: Any]] {
        var holding: Set<String> = []
        var kept: [[String: Any]] = []
        for section in sections.reversed() {
            let items = section["items"] as? [[String: Any]] ?? []
            if !items.isEmpty || (section["id"] as? String).map(holding.contains) == true {
                if let parent = section["in"] as? String { holding.insert(parent) }
                kept.append(section)
            }
        }
        return kept.reversed()
    }

    static func isJSName(_ value: Any?) -> Bool {
        guard let name = value as? String else { return false }
        return matches(jsNamePattern, name) && !jsReserved.contains(name)
    }

    /// Each state value keeps its name and exactly one value (the plugin's _state_rules).
    private static func stateRules(_ state: [[String: Any]]) -> [[String: Any]] {
        var kept: [[String: Any]] = []
        var names: Set<String> = []
        for entry in state {
            guard let name = entry["name"] as? String, isJSName(name), !names.contains(name) else { continue }
            let values = stateValueKeys.filter { entry[$0] != nil }
            guard values.count == 1, let key = values.first, let value = entry[key] else { continue }
            names.insert(name)
            kept.append(["name": name, key: value])
        }
        return kept
    }

    /// The element with the binds that set a value it has, once each (the plugin's _bind_rules).
    private static func bindRules(_ element: [String: Any], targets: Set<String>, controls: inout Controls) -> [String: Any] {
        var element = element
        var binds: [[String: Any]] = []
        for bind in element["bind"] as? [[String: Any]] ?? [] {
            guard let to = bind["to"] as? String, targets.contains(to),
                  !binds.contains(where: { $0["to"] as? String == to }) else { continue }
            if element["kind"] as? String == "field", to == "value" {
                guard let name = bind["expr"] as? String, controls.states.contains(name) else { continue }
            }
            binds.append(bind)
        }
        element["bind"] = binds.isEmpty ? nil : binds
        if !binds.isEmpty { controls.code = true }
        return element
    }

    /// The card with no on and no run button: what's left when no code runs.
    private static func withoutHandlers(_ card: [String: Any]) -> [String: Any] {
        var card = card
        if let actions = card["actions"] as? [[String: Any]] {
            let kept = actions.filter { $0["action"] as? String != "run" }
            card["actions"] = kept.isEmpty ? nil : kept
        }
        if let sections = card["sections"] as? [[String: Any]] {
            card["sections"] = pruned(sections.map { section in
                var section = section
                section["items"] = (section["items"] as? [[String: Any]] ?? []).compactMap { element -> [String: Any]? in
                    if element["kind"] as? String == "button", element["action"] as? String == "run" { return nil }
                    var element = element
                    element["on"] = nil
                    return element
                }
                return section
            })
        }
        return card
    }

    /// The card with no bind: what's left with no state or code to follow.
    private static func withoutBinds(_ card: [String: Any]) -> [String: Any] {
        var card = card
        if let actions = card["actions"] as? [[String: Any]] {
            card["actions"] = actions.map { button in
                var button = button
                button["bind"] = nil
                return button
            }
        }
        if let sections = card["sections"] as? [[String: Any]] {
            card["sections"] = pruned(sections.map { section in
                var section = section
                section["items"] = (section["items"] as? [[String: Any]] ?? []).compactMap { element -> [String: Any]? in
                    // A table with no rows stood only for the ones its bind would bring.
                    if element["kind"] as? String == "table",
                       ((element["table"] as? [String: Any])?["rows"] as? [Any])?.isEmpty != false { return nil }
                    var element = element
                    element["bind"] = nil
                    return element
                }
                return section
            })
        }
        return card
    }

    private static func elementRules(_ element: [String: Any], controls: inout Controls) -> [String: Any]? {
        guard let kind = element["kind"] as? String, let fields = elementFields[kind] else { return nil }
        let element = element.filter { $0.key == "kind" || fields.contains($0.key) }
        for key in elementNeeds[kind] ?? [] where element[key] == nil { return nil }
        switch kind {
        case "image":
            var image = element
            if isHTTPS(element["url"]) {
                image["mtime"] = nil
            } else if !isLocalMedia(element["url"]) {
                return nil
            }
            guard image["bind"] != nil else { return image }
            return bindRules(image, targets: bindTargets["image"] ?? [], controls: &controls)
        case "field":
            guard var field = fieldRules(element, controls: &controls) else { return nil }
            if field["on"] != nil {
                if isJSName(field["on"]) { controls.code = true } else { field["on"] = nil }
            }
            return bindRules(field, targets: bindTargets["field"] ?? [], controls: &controls)
        case "button":
            return buttonRules(element, controls: &controls)
        case "chart", "table":
            guard let given = element[kind] as? [String: Any],
                  let data = kind == "chart" ? chartRules(given) : tableRules(given, allowsNone: bindsRows(element)) else { return nil }
            var element = element
            element[kind] = data
            guard element["bind"] != nil else { return element }
            return bindRules(element, targets: bindTargets[kind] ?? [], controls: &controls)
        default:
            guard element["bind"] != nil else { return element }
            return bindRules(element, targets: bindTargets[kind] ?? [], controls: &controls)
        }
    }

    private static func fieldRules(_ field: [String: Any], controls: inout Controls) -> [String: Any]? {
        guard let id = field["id"] as? String, let input = field["input"] as? String else { return nil }
        if ([id] + ["label", "placeholder"].compactMap({ field[$0] as? String })).contains(where: namesSecret) {
            return nil
        }
        if controls.fields.contains(id) || controls.fields.count == maxFields { return nil }
        var field = field
        for (key, fits) in fieldExtras where !fits.contains(input) { field[key] = nil }
        if let step = field["step"] as? NSNumber, step.doubleValue == 0 { field["step"] = nil }
        if input == "choice" || input == "segmented" {
            // One of each, compared without regard to case: the picker
            // names its rows by their text.
            var options: [String] = []
            for option in field["options"] as? [String] ?? [] where !options.contains(where: { $0.lowercased() == option.lowercased() }) {
                options.append(option)
            }
            guard options.count >= 2 else { return nil }
            field["options"] = options
        }
        if let low = (field["min"] as? NSNumber)?.doubleValue, let high = (field["max"] as? NSNumber)?.doubleValue,
           low > high {
            field["min"] = nil
        }
        if let value = field["value"] as? String {
            field["value"] = fieldValue(value, field: field)
        }
        controls.fields.insert(id)
        return field
    }

    private static func fieldValue(_ value: String, field: [String: Any]) -> String? {
        switch field["input"] as? String {
        case "choice", "segmented":
            return (field["options"] as? [String] ?? []).first { $0.lowercased() == value.lowercased() }
        case "toggle":
            return ["on", "off"].contains(value.lowercased()) ? value.lowercased() : nil
        case "date":
            return isRealDate(value) ? value : nil
        case "number", "slider", "stepper":
            guard matches(numberPattern, value), let number = Double(value) else { return nil }
            if let low = (field["min"] as? NSNumber)?.doubleValue, number < low { return nil }
            if let high = (field["max"] as? NSNumber)?.doubleValue, number > high { return nil }
            return value
        default:
            return value
        }
    }

    /// The button tidied, or nil when it's dropped (the plugin's
    /// _button_rules).
    private static func buttonRules(_ button: [String: Any], controls: inout Controls) -> [String: Any]? {
        guard let action = button["action"] as? String else { return nil }
        var button = button
        if action != "run" { button["on"] = nil }
        if action == "run" {
            // A run button with no code goes before the primary is counted.
            guard isJSName(button["on"]), controls.hasCode else { return nil }
            for key in ["target", "id", "confirm"] { button[key] = nil }
            controls.code = true
        } else if action == "tap" {
            guard let id = button["id"] as? String, isPlainMessage(button["label"] as? String ?? "") else { return nil }
            button["target"] = nil
            guard !controls.taps.contains(id) else { return nil }
            controls.taps.insert(id)
        } else {
            guard let target = button["target"] as? String else { return nil }
            button["id"] = nil
            if action == "open", !isOpenable(target) { return nil }
            if action == "send", !isPlainMessage(target) { return nil }
        }
        if button["bind"] != nil {
            button = bindRules(button, targets: action == "send" || action == "copy" ? ["label", "target"] : ["label"],
                               controls: &controls)
        }
        if button["style"] as? String == "primary" {
            if controls.primary { button["style"] = "plain" }
            controls.primary = true
        }
        return button
    }

    // MARK: Diffs

    private static let diffID = try! NSRegularExpression(pattern: #"^cd-[0-9a-f]{16}$"#)

    /// Whether an id names a diff the host keeps.
    static func isDiffID(_ text: String) -> Bool {
        matches(diffID, text)
    }

    /// A line a patch can hold: + added, - removed, a space unchanged.
    static func isDiffLine(_ line: String) -> Bool {
        guard let first = line.unicodeScalars.first else { return false }
        return first == "+" || first == "-" || first == " "
    }

    /// A hunk keeps the lines a patch can hold (+, - or a space first) and
    /// goes when none is left; a binary file has no lines; an id is the
    /// host's (the plugin's _diff_rules).
    private static func diffRules(_ diff: [String: Any]) -> [String: Any] {
        var diff = diff
        if let id = diff["id"] as? String, !isDiffID(id) { diff["id"] = nil }
        diff["files"] = (diff["files"] as? [[String: Any]] ?? []).map { file in
            var file = file
            if (file["binary"] as? Bool) == true { file["hunks"] = nil }
            let hunks: [[String: Any]] = (file["hunks"] as? [[String: Any]] ?? []).compactMap { hunk in
                let lines = (hunk["lines"] as? [String] ?? []).filter(isDiffLine)
                guard !lines.isEmpty else { return nil }
                var hunk = hunk
                hunk["lines"] = lines
                return hunk
            }
            file["hunks"] = hunks.isEmpty ? nil : hunks
            return file
        }
        return diff
    }

    // MARK: Reviews

    private static let reviewID = try! NSRegularExpression(pattern: #"^rv-[0-9a-f]{16}$"#)
    private static let workRef = try! NSRegularExpression(pattern: #"^W[0-9]{1,6}$"#)

    /// Whether an id names a review the host keeps.
    static func isReviewID(_ text: String) -> Bool {
        matches(reviewID, text)
    }

    /// Whether text is a workstream's ref, like W3.
    static func isWorkRef(_ text: String) -> Bool {
        matches(workRef, text)
    }

    /// A review the host keeps (its id), what it's for, and decisions each
    /// with two or more options of their own ids, a picture's url https
    /// (the plugin's _review_rules).
    private static func reviewRules(_ review: [String: Any]) -> [String: Any]? {
        guard let id = review["id"] as? String, isReviewID(id) else { return nil }
        var review = review
        if let ref = review["for"] as? String, !isWorkRef(ref) { review["for"] = nil }
        var decisions: [[String: Any]] = []
        var seenDecisions: Set<String> = []
        for var decision in review["decisions"] as? [[String: Any]] ?? [] {
            guard let decisionID = decision["id"] as? String, !seenDecisions.contains(decisionID) else { continue }
            var options: [[String: Any]] = []
            var seenOptions: Set<String> = []
            var recommended = false
            for var option in decision["options"] as? [[String: Any]] ?? [] {
                guard let optionID = option["id"] as? String, !seenOptions.contains(optionID) else { continue }
                if option["kind"] as? String == "image" {
                    guard isHTTPS(option["url"]) else { continue }
                } else {
                    option["url"] = nil
                }
                if (option["recommended"] as? Bool) == true {
                    if recommended { option["recommended"] = nil }
                    recommended = true
                }
                seenOptions.insert(optionID)
                options.append(option)
            }
            guard options.count >= 2 else { continue }
            // Only a decision kept holds its id: a later one may still use it.
            seenDecisions.insert(decisionID)
            decision["options"] = options
            decisions.append(decision)
        }
        guard !decisions.isEmpty else { return nil }
        review["decisions"] = decisions
        return review
    }

    /// A whole diff the host kept (GET /boards/diffs), checked as a diff
    /// card's is; nil when it isn't one.
    func normalizeDiff(_ value: Any?) -> [String: Any]? {
        guard let value else { return nil }
        return normalizeCard(["type": "diff", "diff": value])?["diff"] as? [String: Any]
    }

    /// A review round's decisions the host kept (GET /boards/reviews),
    /// checked as a review card's are; empty when none is one.
    func normalizeReviewDecisions(_ value: Any?, id: String) -> [[String: Any]] {
        guard let value,
              let review = normalizeCard(["type": "review", "review": ["id": id, "round": 1, "decisions": value]])?["review"]
                as? [String: Any] else { return [] }
        return review["decisions"] as? [[String: Any]] ?? []
    }

    // MARK: A board's follow-ups

    /// The most follow-ups a board shows (the schema's board.next).
    static let maxFollowUps = 4
    private static let followUpMention = try! NSRegularExpression(pattern: #"@[\w/.~]"#)

    /// The follow-ups worth offering under a board (the plugin's
    /// normalize_next): plain messages only, each once, the first four.
    static func followUps(_ value: Any?) -> [String] {
        guard let list = value as? [Any] else { return [] }
        var kept: [String] = []
        for raw in list {
            guard let given = raw as? String else { continue }
            var text = cleanText(given)
            guard !text.isEmpty else { continue }
            if text.unicodeScalars.count > 200 {
                text = trimmingTrailingWhitespace(String(String.UnicodeScalarView(text.unicodeScalars.prefix(200))))
            }
            if !isPlainMessage(text) { continue }
            if kept.contains(where: { $0.lowercased() == text.lowercased() }) { continue }
            if kept.count == maxFollowUps { break }
            kept.append(text)
        }
        return kept
    }

    private static func placeRules(_ card: inout [String: Any], raw: [String: Any]) {
        let type = card["type"] as? String
        var places = card["places"] as? [Any] ?? []
        if type == "place" {
            places = Array(places.prefix(1))
        }
        // The phone loads photos over https only.
        card["places"] = places.map { place -> Any in
            guard var place = place as? [String: Any], let photo = place["photo"] as? [String: Any], !isHTTPS(photo["url"]) else { return place }
            place["photo"] = nil
            return place
        }
        guard let route = card.removeValue(forKey: "route") as? [String: Any], type == "map" else { return }
        let survived = (raw["places"] as? [Any])?.count == places.count
        guard survived, let to = route["to"] as? Int, to < places.count else { return }
        if let from = route["from"] as? Int, from >= places.count || from == to { return }
        card["route"] = route
    }

    /// A filter can match nothing: a table whose rows follow the state keeps
    /// its place with none.
    private static func bindsRows(_ element: [String: Any]) -> Bool {
        (element["bind"] as? [[String: Any]] ?? []).contains { $0["to"] as? String == "rows" }
    }

    /// The rows with one cell per column; nil with none, unless `allowsNone`.
    private static func tableRules(_ table: [String: Any], allowsNone: Bool = false) -> [String: Any]? {
        let width = (table["columns"] as? [Any])?.count ?? 0
        let rows = (table["rows"] as? [[Any]] ?? []).filter { $0.count == width }
        guard allowsNone || !rows.isEmpty else { return nil }
        var table = table
        table["rows"] = rows
        return table
    }

    /// Four series at most, but a heatmap's twelve rows (the plugin's
    /// MAX_CHART_SERIES).
    static let maxChartSeries = 4

    /// The series that fit the labels, as many as the kind draws: one for a
    /// pie, a donut, a waterfall and a histogram, never negative but for a
    /// waterfall's changes; two at least for scatter and range.
    private static func chartRules(_ chart: [String: Any]) -> [String: Any]? {
        let count = (chart["labels"] as? [Any])?.count ?? 0
        var series = (chart["series"] as? [[String: Any]] ?? []).filter { ($0["values"] as? [Any])?.count == count }
        let kind = (chart["kind"] as? String).flatMap(RichChart.Kind.init(rawValue:))
        switch kind {
        case .range:
            series = series.count < 2 ? [] : Array(series.prefix(2))
        case .scatter:
            series = series.count < 2 ? [] : Array(series.prefix(maxChartSeries))
        case .heatmap:
            break
        case let kind where kind?.isSingle != true:
            series = Array(series.prefix(maxChartSeries))
        default:
            series = Array(series.prefix(1))
            if kind != .waterfall, let values = series.first?["values"] as? [Any], values.contains(where: { (($0 as? NSNumber)?.doubleValue ?? 0) < 0 }) {
                series = []
            }
        }
        guard !series.isEmpty else { return nil }
        var chart = chart
        chart["series"] = series
        return chart
    }

    // MARK: Tool definitions

    /// The `cards` parameter of a live model's tool, in Gemini's schema
    /// dialect (upper-case types; Grok's and GPT's sessions lower-case them
    /// again). Formats are left out: Gemini knows none of them.
    /// The kinds a live model isn't offered: a diff comes from a patch
    /// Hermes read on its host, which a call's model has none of.
    /// Nor a review, whose options the host keeps and which the user marks
    /// in a chat.
    static let notLiveTypes: Set<String> = ["diff", "review"]

    func liveToolParameter(description: String) -> [String: Any] {
        var live = card
        var properties = live["properties"] as? [String: Any] ?? [:]
        for type in Self.notLiveTypes { properties[type] = nil }
        properties["frames"] = nil
        // Card code isn't run on the call screen yet: no state, code, binds,
        // ons, run buttons or nested sections for a live model.
        properties["state"] = nil
        properties["code"] = nil
        if var kind = properties["type"] as? [String: Any], let kinds = kind["enum"] as? [String] {
            kind["enum"] = kinds.filter { !Self.notLiveTypes.contains($0) }
            properties["type"] = kind
        }
        // A call has no chat to hear a tap or take a message, and nothing to
        // send a field with: a live model's buttons open and copy only.
        if var actions = properties["actions"] as? [String: Any] {
            actions["items"] = Self.openAndCopyOnly(actions["items"])
            properties["actions"] = actions
        }
        if var sections = properties["sections"] as? [String: Any], var section = sections["items"] as? [String: Any],
           var sectionProperties = section["properties"] as? [String: Any],
           var items = sectionProperties["items"] as? [String: Any],
           var element = Self.openAndCopyOnly(items["items"]) as? [String: Any],
           var elementProperties = element["properties"] as? [String: Any],
           var kind = elementProperties["kind"] as? [String: Any], let kinds = kind["enum"] as? [String] {
            // Charts and tables have their own cards there.
            kind["enum"] = kinds.filter { !["field", "chart", "table"].contains($0) }
            elementProperties["kind"] = kind
            // Its words name only the kinds left.
            element["description"] = "One element. text: text with a role and tone. metric: a big value with a label. badge: a short tag. "
                + "icon: an SF Symbol. image: a picture. progress: a bar from 0 to 1. divider: a line. button: an action."
            for key in ["chart", "table", "input", "lines", "options", "min", "max", "step", "placeholder", "id", "on", "bind"] {
                elementProperties[key] = nil
            }
            element["properties"] = elementProperties
            items["items"] = element
            sectionProperties["items"] = items
            for key in ["id", "in", "columns", "label"] { sectionProperties[key] = nil }
            if var layout = sectionProperties["layout"] as? [String: Any], let layouts = layout["enum"] as? [String] {
                layout["enum"] = layouts.filter { $0 == "column" || $0 == "row" }
                layout["description"] = "column (the default) stacks its elements; row puts them side by side."
                sectionProperties["layout"] = layout
            }
            section["properties"] = sectionProperties
            sections["items"] = section
            properties["sections"] = sections
        }
        live["properties"] = properties
        return [
            "type": "ARRAY",
            "maxItems": maxCards,
            "description": description,
            "items": Self.geminiSchema(live),
        ]
    }

    /// A button's schema with only open and copy left, and no tap id.
    private static func openAndCopyOnly(_ value: Any?) -> Any? {
        guard var button = value as? [String: Any], var properties = button["properties"] as? [String: Any],
              var action = properties["action"] as? [String: Any], let actions = action["enum"] as? [String] else {
            return value
        }
        action["enum"] = actions.filter { $0 == "open" || $0 == "copy" }
        action["description"] = "open: open target, an https link or a maps:, tel:, sms:, mailto:, calshow: or x-apple-reminderkit: link. copy: copy target."
        properties["action"] = action
        properties["id"] = nil
        properties["confirm"] = nil
        properties["on"] = nil
        properties["bind"] = nil
        button["properties"] = properties
        return button
    }

    private static func geminiSchema(_ schema: [String: Any]) -> [String: Any] {
        var converted: [String: Any] = [:]
        for (key, value) in schema {
            switch key {
            case "type":
                converted[key] = (value as? String)?.uppercased() ?? value
            case "format":
                continue
            case "properties":
                var properties: [String: Any] = [:]
                for (name, inner) in value as? [String: Any] ?? [:] {
                    if let inner = inner as? [String: Any] { properties[name] = geminiSchema(inner) }
                }
                converted[key] = properties
            case "items":
                if let inner = value as? [String: Any] { converted[key] = geminiSchema(inner) }
            default:
                converted[key] = value
            }
        }
        return converted
    }
}
