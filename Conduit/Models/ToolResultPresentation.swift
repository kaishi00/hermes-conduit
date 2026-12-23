//
//  ToolResultPresentation.swift
//  Conduit
//
//  What an opened tool row shows first: the part of a bundled Hermes
//  tool's result a person reads (a command's output, a plan, a diff, the
//  pages a search found, the file it made), read from the stored result
//  itself so a reloaded chat shows the same as a live one. The raw result
//  stays below it, pretty-printed.
//

import Foundation

/// The readable part of one bundled Hermes tool's stored result.
struct ToolResultPresentation: Equatable {
    /// One task of a todo plan, as the tool last left it.
    struct TodoItem: Equatable, Identifiable {
        enum Status: String, Equatable {
            case pending
            case inProgress = "in_progress"
            case completed
            case cancelled
        }

        var id: String
        var content: String
        var status: Status
        /// How deep it sits under its parent tasks (0 for a top-level one).
        var depth: Int = 0
    }

    /// A web page a tool returned, or an item it couldn't read.
    struct Link: Equatable, Identifiable {
        var title: String
        /// Empty for an item Hermes couldn't read at all (no usable URL).
        var url: String
        var snippet: String?
        /// The page couldn't be read: what Hermes said instead.
        var error: String?
        /// The item's place in the result: tells apart failed items with no
        /// URL, which can repeat word for word.
        var position = 0
        var id: String { url.isEmpty ? "error:\(position)" : url }
        /// Only an http(s) page is opened from the row.
        var opensPage: Bool { ToolResultPresentation.isWebURL(url) }
    }

    enum Body: Equatable {
        /// A todo list: the whole plan as the tool last left it.
        case todos([TodoItem])
        /// A unified diff of the change the call made.
        case diff(String)
        /// Plain text the tool produced (a command's output, a file's
        /// contents, an image description).
        case text(String)
        /// Web pages: what a search or extract returned, or a file a tool
        /// made that lives on the web (opened, never fetched by the row).
        case links([Link])
        /// A file a tool made on the Hermes host (a picture, audio, a
        /// screenshot), drawn by the chat's own media rendering.
        case media([String])
    }

    /// Nil when the result has only a status worth showing (an exit code,
    /// an error, a notice).
    var body: Body?
    /// The picture the call looked at, drawn over `body` (issue 5279): a
    /// file on the Hermes host as `.media`, one on the web as `.links`.
    var lookedAt: Body?
    /// A failed call's own words.
    var error: String?
    /// A command's exit status, when it isn't 0.
    var exitCode: Int?
    /// Hermes' note that it fell back to another backend.
    var notice: String?

    /// The most lines an opened row draws of a raw Input or Output.
    static let displayLineLimit = 500

    /// Above this size the result is shown raw: parsing and reformatting a
    /// very large result on the main thread would stall scrolling.
    static let parseLimit = 65_536

    /// Bundled tools by every name Hermes has registered them under (the
    /// current name first, then the legacy alias).
    private static let todoTools: Set<String> = ["todo_list", "todo"]
    private static let commandTools: Set<String> = ["terminal", "process_manage", "process", "execute_code"]

    /// The host files the row draws, in order.
    var mediaPaths: [String] {
        [lookedAt, body].flatMap { part -> [String] in
            if case .media(let paths)? = part { return paths }
            return []
        }
    }

    /// The readable part of `output` for the `toolName` call, or nil when
    /// Conduit has nothing to add to the raw result: the tool isn't one it
    /// knows, or the result isn't the shape Hermes writes. `input` is the
    /// call's arguments, which alone name the picture a look was at.
    static func make(toolName: String, input: String? = nil, output: String?) -> ToolResultPresentation? {
        let name = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lookedAt = readsInput(name) ? picture(jsonObject(input)?["image_url"]) : nil
        guard let object = jsonObject(output) else {
            // A model that sees pictures itself gets the picture, and the
            // result is only a line saying so.
            return output == nil ? nil : lookedAt.map { ToolResultPresentation(lookedAt: $0) }
        }
        let error = text(object["error"])
        let notice = text(object["fallback_warning"])
        var exitCode: Int?
        if let number = object["exit_code"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(), number.intValue != 0 {
            exitCode = number.intValue
        }

        let body: Body?
        switch name {
        case _ where todoTools.contains(name):
            body = todos(object["todos"]).map(Body.todos)
        case "patch":
            body = text(object["diff"]).map(Body.diff)
        case _ where commandTools.contains(name):
            // process_manage's poll answers with a preview of the output.
            body = (text(object["output"]) ?? text(object["output_preview"])).map(Body.text)
        case "read_file":
            body = text(object["content"]).map(Body.text)
        case "web_search":
            let data = object["data"] as? [String: Any]
            body = links(data?["web"], snippetKey: "description").map(Body.links)
        case "web_extract":
            let data = object["data"] as? [String: Any]
            body = (links(object["results"], snippetKey: nil) ?? links(data?["results"], snippetKey: nil)).map(Body.links)
        case "vision_analyze":
            body = text(object["analysis"]).map(Body.text)
        case "image_generate":
            body = file(object["image"])
        case "text_to_speech":
            // A long reading comes back in parts: `file_path` is the first.
            body = files(object["file_paths"]) ?? file(object["file_path"])
        case _ where name.hasPrefix("browser_"):
            body = file(object["screenshot_path"]) ?? text(object["analysis"]).map(Body.text)
        default:
            body = nil
        }

        // A look that failed says why; its picture may never have been read.
        let seen = error == nil ? lookedAt : nil
        guard body != nil || seen != nil || error != nil || exitCode != nil || notice != nil else { return nil }
        return ToolResultPresentation(body: body, lookedAt: seen, error: error, exitCode: exitCode, notice: notice)
    }

    /// The tools whose readable part needs the call's arguments too.
    private static func readsInput(_ name: String) -> Bool { name == "vision_analyze" }

    /// `make`, remembered per result: an opened row is drawn again on every
    /// change to its message, and with tools expanded by default every
    /// settled row would parse its result each time.
    static func cached(toolName: String, input: String?, output: String?) -> ToolResultPresentation? {
        guard var output else { return nil }
        let name = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Kept only when read: a picture sent as a data URL is far too long
        // to parse or keep.
        let input = readsInput(name) && (input?.utf8.count ?? 0) <= parseLimit ? input : nil
        if output.utf8.count > parseLimit {
            // A live look's result can hold the picture itself: the call's
            // arguments still name it.
            guard input != nil else { return nil }
            output = ""
        }
        let bytes = output.utf8.count
        // A short key; the hit is checked against the whole result, so a
        // hash collision only costs a parse.
        let key = "\(name):\(bytes):\(output.hashValue):\(input?.hashValue ?? 0)" as NSString
        if let hit = memo.object(forKey: key), hit.toolName == name, hit.input == input, hit.output == output {
            return hit.value
        }
        let value = make(toolName: name, input: input, output: output)
        memo.setObject(Memo(toolName: name, input: input, output: output, value: value), forKey: key,
                       cost: bytes + (input?.utf8.count ?? 0))
        return value
    }

    private final class Memo {
        let toolName: String
        let input: String?
        let output: String
        let value: ToolResultPresentation?
        init(toolName: String, input: String?, output: String, value: ToolResultPresentation?) {
            self.toolName = toolName
            self.input = input
            self.output = output
            self.value = value
        }
    }

    private static let memo: NSCache<NSString, Memo> = {
        let cache = NSCache<NSString, Memo>()
        cache.countLimit = 256
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    /// `prettyJSON`, remembered per text like `cached`: an opened row's
    /// Input and Output are drawn again on every change to its message.
    static func cachedPrettyJSON(_ text: String?) -> String? {
        guard let text else { return nil }
        let bytes = text.utf8.count
        guard bytes <= parseLimit else { return nil }
        let key = "\(bytes):\(text.hashValue)" as NSString
        if let hit = prettyMemo.object(forKey: key), hit.text == text { return hit.pretty }
        // Indenting must not push a result past what the row shows: a long
        // compact result stays readable whole on fewer lines.
        let pretty = prettyJSON(text).flatMap { formatted in
            formatted.reduce(into: 1) { lines, character in if character == "\n" { lines += 1 } } <= displayLineLimit
                ? formatted : nil
        }
        prettyMemo.setObject(PrettyMemo(text: text, pretty: pretty), forKey: key, cost: bytes + (pretty?.utf8.count ?? 0))
        return pretty
    }

    private final class PrettyMemo {
        let text: String
        let pretty: String?
        init(text: String, pretty: String?) {
            self.text = text
            self.pretty = pretty
        }
    }

    private static let prettyMemo: NSCache<NSString, PrettyMemo> = {
        let cache = NSCache<NSString, PrettyMemo>()
        cache.countLimit = 256
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    /// `text` reformatted with sorted keys and indentation when it is a JSON
    /// object or array under `parseLimit`; nil for anything else, which is
    /// shown as it came.
    static func prettyJSON(_ text: String?) -> String? {
        guard let text, text.utf8.count <= parseLimit else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first == "{" || first == "[",
              let data = trimmed.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data),
              JSONSerialization.isValidJSONObject(value),
              let pretty = try? JSONSerialization.data(
                  withJSONObject: value,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ) else { return nil }
        return String(data: pretty, encoding: .utf8)
    }

    /// A host file as a `MEDIA:` tag, so the chat's own media rendering
    /// draws it (inline pictures and audio, a file card for the rest).
    static func mediaTag(for path: String) -> String {
        "MEDIA:`\(path)`"
    }

    /// An http(s) URL with a host, the only links a tool row opens.
    static func isWebURL(_ string: String) -> Bool {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false else { return false }
        return true
    }

    // MARK: - Reading

    private static func jsonObject(_ text: String?) -> [String: Any]? {
        guard let text, text.utf8.count <= parseLimit,
              let data = unwrappingUntrustedBlocks(text).data(using: .utf8),
              !data.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The result inside Hermes' `<untrusted_tool_result source="…">`
    /// blocks. Hermes stores web and browser results wrapped this way (a
    /// header line, a fixed notice paragraph, the result, a closing line;
    /// `agent/tool_dispatch_helpers.py` `_maybe_wrap_untrusted`), possibly
    /// more than once, while the live event carries the bare result.
    /// Anything else comes back trimmed and otherwise unchanged.
    static func unwrappingUntrustedBlocks(_ text: String) -> String {
        var current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let opening = "<untrusted_tool_result source=\""
        let closing = "</untrusted_tool_result>"
        while current.hasPrefix(opening), current.hasSuffix(closing),
              let header = current.range(of: "\n"),
              let notice = current.range(of: "\n\n", range: header.upperBound..<current.endIndex) {
            let end = current.index(current.endIndex, offsetBy: -closing.count)
            guard notice.upperBound <= end else { break }
            current = String(current[notice.upperBound..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return current
    }

    private static func text(_ value: Any?) -> String? {
        guard let string = value as? String,
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return string.trimmingCharacters(in: .newlines)
    }

    /// A file a tool made: an absolute path on the Hermes host (POSIX,
    /// `~/` or a Windows drive, as `MEDIA:` tags take them) is drawn; a web
    /// URL is offered as a link. Nil for anything else (a data URL, a
    /// relative path).
    private static func file(_ value: Any?) -> Body? {
        guard let reference = text(value)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !reference.contains("\n"), !reference.contains("`") else { return nil }
        if isWebURL(reference) {
            return .links([Link(title: reference, url: reference)])
        }
        let isWindowsPath = reference.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        if reference.hasPrefix("/") || reference.hasPrefix("~/") || isWindowsPath {
            return .media([reference])
        }
        return nil
    }

    /// The picture a call was given, as `file` takes one; a `file://`
    /// address is the path in it.
    private static func picture(_ value: Any?) -> Body? {
        guard let reference = text(value)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        guard reference.lowercased().hasPrefix("file://") else { return file(reference) }
        return file(String(reference.dropFirst("file://".count)))
    }

    /// Every part in `file_paths`, when each is a file the row can show.
    private static func files(_ value: Any?) -> Body? {
        guard let paths = value as? [Any], !paths.isEmpty else { return nil }
        var media: [String] = []
        for path in paths {
            guard case .media(let parts)? = file(path) else { return nil }
            media += parts
        }
        return .media(media)
    }

    private static func todos(_ value: Any?) -> [TodoItem]? {
        guard let rows = value as? [[String: Any]] else { return nil }
        var parents: [String: String] = [:]
        var usedIDs = Set<String>()
        var items = rows.enumerated().compactMap { index, row -> TodoItem? in
            guard let content = text(row["content"]) else { return nil }
            let status = (row["status"] as? String).flatMap { TodoItem.Status(rawValue: $0.lowercased()) } ?? .pending
            // A repeated id would merge rows in the checklist.
            let given = text(row["id"]) ?? "todo-\(index)"
            var id = given
            var attempt = index
            while !usedIDs.insert(id).inserted {
                id = "\(given)#\(attempt)"
                attempt += 1
            }
            if let parent = text(row["parent"]) { parents[id] = parent }
            return TodoItem(id: id, content: content, status: status)
        }
        // A subtask is indented under its parent. A parent that isn't in
        // the list, or a loop, stops the count where it breaks.
        let known = Set(items.map(\.id))
        for index in items.indices {
            var seen: Set<String> = [items[index].id]
            var depth = 0
            var current = items[index].id
            while let parent = parents[current], known.contains(parent), seen.insert(parent).inserted {
                depth += 1
                current = parent
            }
            items[index].depth = depth
        }
        return items.isEmpty ? nil : items
    }

    private static func links(_ value: Any?, snippetKey: String?) -> [Link]? {
        guard let rows = value as? [[String: Any]] else { return nil }
        var seen = Set<String>()
        let items = rows.enumerated().compactMap { position, row -> Link? in
            let error = text(row["error"])
            let url = text(row["url"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if isWebURL(url) {
                guard seen.insert(url).inserted else { return nil }
                let snippet = snippetKey.flatMap { text(row[$0]) }
                return Link(title: text(row["title"]) ?? url, url: url, snippet: snippet, error: error)
            }
            // An item Hermes couldn't read still says why, without a link.
            guard let error else { return nil }
            return Link(title: url.isEmpty ? (text(row["title"]) ?? "") : url, url: "", snippet: nil, error: error, position: position)
        }
        return items.isEmpty ? nil : items
    }
}
